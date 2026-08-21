defmodule Crank.ServerJournalTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Crank.Journal.ETS

  defmodule PingPong do
    @moduledoc false
    # :idle --go--> :work --done--> :idle. :work sends {:effect, visit} to dest.
    # dest and a visit counter live in memory; the send is the observable effect.
    use Crank

    @impl true
    def start(opts), do: {:ok, :idle, %{dest: opts[:dest]}}

    @impl true
    def turn(:go, :idle, m), do: {:next, :work, m}
    def turn(:done, :work, m), do: {:next, :idle, m}

    @impl true
    def wants(:work, %{dest: dest}), do: [{:send, dest, :work_effect}]
    def wants(_state, _memory), do: []
  end

  defmodule DuplicateWants do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:go, :idle, m), do: {:next, :work, m}

    @impl true
    def wants(:work, _), do: [{:send, :x, :y}, {:send, :x, :y}]
    def wants(_, _), do: []
  end

  defmodule DualTick do
    @moduledoc false
    # One visit declares {:next, :tick} and {:after, 0, :tick}. Those share a
    # gen_statem payload and used to collapse to one pending row. Both must
    # fire, and resume must not fire a third.
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{ticks: 0}}

    @impl true
    def turn(:go, :idle, m), do: {:next, :busy, m}
    def turn(:tick, :busy, m), do: {:stay, %{m | ticks: m.ticks + 1}}

    @impl true
    def wants(:busy, _), do: [{:next, :tick}, {:after, 0, :tick}]
    def wants(_, _), do: []

    @impl true
    def reading(:busy, m), do: m.ticks
    def reading(state, _), do: state
  end

  describe "re-entry of a state on a later visit fires its wants again" do
    test "two visits of :work produce two sends" do
      dest = self()
      journal = ETS.new()
      {:ok, pid} = Crank.Server.start_link(PingPong, [dest: dest], journal: journal, id: :pp)

      Crank.Server.turn(pid, :go)
      assert_receive :work_effect, 200

      Crank.Server.turn(pid, :done)
      Crank.Server.turn(pid, :go)
      assert_receive :work_effect, 200

      refute_received :work_effect
      Crank.Server.stop(pid)
    end
  end

  describe "journal suppresses replayed visits" do
    test "resume of a visit whose send already recorded does not refire" do
      dest = self()
      journal = ETS.new()
      {:ok, pid} = Crank.Server.start_link(PingPong, [dest: dest], journal: journal, id: :pp)

      Crank.Server.turn(pid, :go)
      assert_receive :work_effect, 200
      snap = Crank.Server.snapshot(pid)
      Crank.Server.stop(pid)

      {:ok, pid2} = Crank.Server.resume(snap, journal: journal, id: :pp)
      refute_received :work_effect
      assert Crank.Server.reading(pid2) == :work
      Crank.Server.stop(pid2)
    end

    test "without a journal, resume refires the current state's wants (baseline)" do
      dest = self()
      {:ok, pid} = Crank.Server.start_link(PingPong, dest: dest)
      Crank.Server.turn(pid, :go)
      assert_receive :work_effect, 200
      snap = Crank.Server.snapshot(pid)
      Crank.Server.stop(pid)

      {:ok, pid2} = Crank.Server.resume(snap)
      assert_receive :work_effect, 200
      Crank.Server.stop(pid2)
    end

    test "replaying a tape through Crank.replay/3 fires nothing" do
      dest = self()
      machine = Crank.replay(PingPong, [:go], start: [dest: dest])
      assert machine.state == :work
      refute_received :work_effect
    end
  end

  describe "distinct wants that share a payload" do
    test "both fire, and resume does not fire a third" do
      journal = ETS.new()
      {:ok, pid} = Crank.Server.start_link(DualTick, [], journal: journal, id: :dual)

      _ = Crank.Server.turn(pid, :go)
      # `turn/2` replies before `{:next, event}` internals run; a later call
      # is queued after those internals.
      assert 2 == Crank.Server.reading(pid)
      snap = Crank.Server.snapshot(pid)
      Crank.Server.stop(pid)

      {:ok, pid2} = Crank.Server.resume(snap, journal: journal, id: :dual)
      assert 2 == Crank.Server.reading(pid2)
      Crank.Server.stop(pid2)
    end
  end

  describe "duplicate wants in one visit" do
    test "interpreting a visit with two identical wants raises" do
      Process.flag(:trap_exit, true)
      {:ok, pid} = Crank.Server.start_link(DuplicateWants, [])

      exit_reason = catch_exit(Crank.Server.turn(pid, :go))
      assert inspect(exit_reason) =~ "duplicate wants"
    end
  end

  describe "crash, snapshot, resume (at-least-once default)" do
    property "fired effects after crash+resume equal an uninterrupted run" do
      check all(
              events <- list_of(member_of([:go, :done]), min_length: 0, max_length: 20),
              crash_after <- integer(0..max(length(events), 1)),
              max_runs: 40
            ) do
        events = legalize(events)

        dest_u = collector()
        {:ok, pid_u} = Crank.Server.start_link(PingPong, dest: dest_u)
        Enum.each(events, fn e -> safe_turn(pid_u, e) end)
        _ = Crank.Server.snapshot(pid_u)
        Crank.Server.stop(pid_u)
        uninterrupted = drain(dest_u)

        dest_c = collector()
        journal = ETS.new()

        {:ok, pid_c} =
          Crank.Server.start_link(PingPong, [dest: dest_c], journal: journal, id: :pp)

        {prefix, suffix} = Enum.split(events, min(crash_after, length(events)))
        Enum.each(prefix, fn e -> safe_turn(pid_c, e) end)
        snap = Crank.Server.snapshot(pid_c)
        Crank.Server.stop(pid_c)

        {:ok, pid_c2} = Crank.Server.resume(snap, journal: journal, id: :pp)
        Enum.each(suffix, fn e -> safe_turn(pid_c2, e) end)
        Crank.Server.stop(pid_c2)
        crashed = drain(dest_c)

        # At-least-once: crashed may only exceed uninterrupted by copies of
        # effect terms that uninterrupted already produced. With crash-after-
        # completed-turn, the journal makes the two equal.
        assert crashed == uninterrupted or extra_only_duplicates?(uninterrupted, crashed)
      end
    end
  end

  # Keep only events the machine handles in sequence, dropping illegal ones
  # by simulating on a pure machine.
  defp legalize(events) do
    {_m, kept} =
      Enum.reduce(events, {Crank.new(PingPong, dest: self()), []}, fn event, {machine, acc} ->
        if Crank.can_turn?(machine, event) do
          {Crank.turn(machine, event), acc ++ [event]}
        else
          {machine, acc}
        end
      end)

    kept
  end

  defp safe_turn(pid, event) do
    Crank.Server.turn(pid, event)
  catch
    :exit, _ -> :ok
  end

  defp collector do
    parent = self()

    spawn(fn ->
      loop = fn loop_fun, acc ->
        receive do
          {:drain, from} -> send(from, {:collected, Enum.reverse(acc)})
          msg -> loop_fun.(loop_fun, [msg | acc])
        end
      end

      send(parent, {:collector_ready, self()})
      loop.(loop, [])
    end)

    receive do
      {:collector_ready, pid} -> pid
    after
      500 -> flunk("collector did not start")
    end
  end

  defp drain(dest) do
    send(dest, {:drain, self()})

    receive do
      {:collected, msgs} -> msgs
    after
      500 -> []
    end
  end

  defp extra_only_duplicates?(uninterrupted, crashed) do
    u = Enum.frequencies(uninterrupted)
    c = Enum.frequencies(crashed)

    Enum.all?(c, fn {term, count} ->
      Map.get(u, term, 0) > 0 and count >= Map.get(u, term, 0)
    end) and MapSet.subset?(MapSet.new(Map.keys(c)), MapSet.new(Map.keys(u)))
  end
end
