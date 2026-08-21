defmodule Crank.ServerDeadlinesTest do
  use ExUnit.Case, async: true

  alias Crank.Clock.Manual
  alias Crank.Journal.ETS

  defmodule Timed do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :waiting, m}
    def turn(:timeout, :waiting, m), do: {:next, :expired, m}
    def turn(:timeout, :expired, m), do: {:stay, m}

    @impl true
    def wants(:waiting, _), do: [{:after, 60_000, :timeout}]
    def wants(_, _), do: []
  end

  setup do
    {:ok, clock} = Manual.start_link(0)
    journal = ETS.new()
    {:ok, clock: clock, journal: journal}
  end

  test "kill and restore mid-timeout: remaining time matches the original duration", %{
    clock: clock,
    journal: journal
  } do
    {:ok, pid} =
      Crank.Server.start_link(Timed, [],
        journal: journal,
        id: :timed,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    assert Crank.Server.reading(pid) == :waiting

    # 55 of 60 seconds have elapsed. Snapshot and kill.
    Manual.advance(clock, 55_000)
    snap = Crank.Server.snapshot(pid)
    Crank.Server.stop(pid)

    {:ok, pid2} =
      Crank.Server.resume(snap, journal: journal, id: :timed, clock: clock)

    assert Crank.Server.reading(pid2) == :waiting

    # 5 seconds remain. Advance to the original deadline and sync.
    Manual.advance(clock, 5_000)
    Crank.Server.sync_clock(pid2)
    assert Crank.Server.reading(pid2) == :expired

    # Total elapsed on the clock is 60_000, matching the declared duration.
    assert Manual.monotonic(clock) == 60_000
    Crank.Server.stop(pid2)
  end

  test "resume plus current wants does not duplicate or reset the same timer", %{
    clock: clock,
    journal: journal
  } do
    {:ok, pid} =
      Crank.Server.start_link(Timed, [],
        journal: journal,
        id: :timed,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    Manual.advance(clock, 55_000)
    snap = Crank.Server.snapshot(pid)
    assert map_size(snap.pending) == 1
    [{id, %{deadline: deadline}}] = Map.to_list(snap.pending)
    Crank.Server.stop(pid)

    {:ok, pid2} =
      Crank.Server.resume(snap, journal: journal, id: :timed, clock: clock)

    snap2 = Crank.Server.snapshot(pid2)
    assert map_size(snap2.pending) == 1
    assert Map.keys(snap2.pending) == [id]
    assert snap2.pending[id].deadline == deadline
    Crank.Server.stop(pid2)

    {:ok, pid3} =
      Crank.Server.resume(snap2, journal: journal, id: :timed, clock: clock)

    snap3 = Crank.Server.snapshot(pid3)
    assert map_size(snap3.pending) == 1
    assert Map.keys(snap3.pending) == [id]
    assert snap3.pending[id].deadline == deadline
    Crank.Server.stop(pid3)
  end

  test "resume without journal keeps restored deadline when wants re-declares the timer", %{
    clock: clock
  } do
    {:ok, pid} = Crank.Server.start_link(Timed, [], id: :timed, clock: clock)
    Crank.Server.turn(pid, :arm)
    Manual.advance(clock, 55_000)
    snap = Crank.Server.snapshot(pid)
    [{id, %{deadline: deadline}}] = Map.to_list(snap.pending)
    Crank.Server.stop(pid)

    {:ok, pid2} = Crank.Server.resume(snap, id: :timed, clock: clock)
    snap2 = Crank.Server.snapshot(pid2)
    assert map_size(snap2.pending) == 1
    assert snap2.pending[id].deadline == deadline
    Crank.Server.stop(pid2)
  end

  test "restore after the deadline passed delivers the event immediately and once", %{
    clock: clock,
    journal: journal
  } do
    {:ok, pid} =
      Crank.Server.start_link(Timed, [],
        journal: journal,
        id: :timed,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    snap = Crank.Server.snapshot(pid)
    Crank.Server.stop(pid)

    Manual.advance(clock, 70_000)

    {:ok, pid2} =
      Crank.Server.resume(snap, journal: journal, id: :timed, clock: clock)

    # remaining is 0, so the timeout is injected as an internal event during init.
    assert Crank.Server.reading(pid2) == :expired

    # A second sync must not deliver it again (would stay in :expired anyway,
    # but visit_seq would bump if it were a :next). Confirm visit_seq is 2:
    # idle(0) --arm--> waiting(1) --timeout--> expired(2).
    snap2 = Crank.Server.snapshot(pid2)
    assert snap2.visit_seq == 2
    assert snap2.state == :expired

    Crank.Server.sync_clock(pid2)
    snap3 = Crank.Server.snapshot(pid2)
    assert snap3.visit_seq == 2
    Crank.Server.stop(pid2)
  end

  test "duration is measured from first arrival in the state, not from process start", %{
    clock: clock,
    journal: journal
  } do
    Manual.advance(clock, 10_000)

    {:ok, pid} =
      Crank.Server.start_link(Timed, [],
        journal: journal,
        id: :timed,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    # Deadline is 10_000 + 60_000 = 70_000, not 60_000 from process boot.
    Manual.advance(clock, 59_000)
    Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :waiting

    Manual.advance(clock, 1_000)
    Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :expired
    Crank.Server.stop(pid)
  end

  defmodule NamedTimed do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{armed: false}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :waiting, %{m | armed: true}}
    def turn(:disarm, :waiting, m), do: {:next, :waiting, %{m | armed: false}}
    def turn(:fired, :waiting, m), do: {:next, :expired, m}

    @impl true
    def wants(:waiting, %{armed: true}), do: [{:after, :shot, 60_000, :fired}]
    def wants(:waiting, %{armed: false}), do: [{:cancel, :shot}]
    def wants(_, _), do: []
  end

  test "manual-clock cancel drops pending so sync_clock does not deliver", %{
    clock: clock,
    journal: journal
  } do
    {:ok, pid} =
      Crank.Server.start_link(NamedTimed, [],
        journal: journal,
        id: :named,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    Crank.Server.turn(pid, :disarm)
    Manual.advance(clock, 60_000)
    Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :waiting
    Crank.Server.stop(pid)
  end

  defmodule CrossStateNamed do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :armed, m}
    def turn(:advance, :armed, m), do: {:next, :later, m}
    def turn(:fired, :later, m), do: {:next, :done, m}
    def turn(:fired, :armed, m), do: {:next, :done, m}

    @impl true
    def wants(:armed, _), do: [{:after, :shot, 60_000, :fired}]
    def wants(_, _), do: []
  end

  test "named timeout survives snapshot/resume after leaving the arming state", %{
    clock: clock,
    journal: journal
  } do
    {:ok, pid} =
      Crank.Server.start_link(CrossStateNamed, [],
        journal: journal,
        id: :cross,
        clock: clock
      )

    Crank.Server.turn(pid, :arm)
    Crank.Server.turn(pid, :advance)
    assert Crank.Server.reading(pid) == :later

    snap = Crank.Server.snapshot(pid)
    assert map_size(snap.pending) == 1
    Crank.Server.stop(pid)

    {:ok, pid2} =
      Crank.Server.resume(snap, journal: journal, id: :cross, clock: clock)

    assert Crank.Server.reading(pid2) == :later
    Manual.advance(clock, 60_000)
    Crank.Server.sync_clock(pid2)
    assert Crank.Server.reading(pid2) == :done
    Crank.Server.stop(pid2)
  end
end
