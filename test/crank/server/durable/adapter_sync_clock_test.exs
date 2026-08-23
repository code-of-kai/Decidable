defmodule Crank.Server.Durable.AdapterSyncClockTest do
  use ExUnit.Case, async: true

  alias Crank.Clock.Manual
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.Durable

  defmodule CountClock do
    def unix_ms({clock, counter}) do
      Agent.update(counter, &(&1 + 1))
      Crank.Clock.unix_ms(clock)
    end

    def monotonic({clock, _counter}), do: Crank.Clock.monotonic(clock)
  end

  defmodule JumpAfterFirst do
    def unix_ms(agent) do
      Agent.get_and_update(agent, fn
        {now, 0} -> {now, {now + 10_000, 1}}
        {now, n} -> {now, {now, n + 1}}
      end)
    end

    def monotonic(agent), do: unix_ms(agent)
  end

  defmodule Wait do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :waiting, m}
    def turn(:fired, :waiting, m), do: {:next, :expired, m}

    @impl true
    def wants(:waiting, _), do: [{:after, 5, :fired}]
    def wants(_, _), do: []
  end

  defmodule Chain do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :wait, m}
    def turn(:due, :wait, m), do: {:next, :zero, m}
    def turn(:zero, :zero, m), do: {:next, :nxt, m}
    def turn(:go, :nxt, m), do: {:next, :done, m}

    @impl true
    def wants(:wait, _), do: [{:after, 50, :due}, {:after, :later, 5_000, :later}]
    def wants(:zero, _), do: [{:after, 0, :zero}]
    def wants(:nxt, _), do: [{:next, :go}]
    def wants(_, _), do: []
  end

  defmodule JumpWait do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :wait, m}

    @impl true
    def wants(:wait, _), do: [{:after, 60_000, :soon}, {:after, :later, 5_000, :later}]
    def wants(_, _), do: []
  end

  defmodule BlockDue do
    use Crank

    @impl true
    def start(gate), do: {:ok, :idle, %{gate: gate}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :wait, m}
    def turn(:due, :wait, m), do: {:next, :nxt, m}

    def turn(:go, :nxt, m) do
      # crank-allow: CRANK_PURITY_005
      # reason: fixture deliberately blocks inside turn/3 so the test can observe Durable's behaviour while a callback is still unreturned; the impurity is the thing under test
      receive do
        :continue -> {:next, :done, m}
      end
    end

    @impl true
    def wants(:wait, _), do: [{:after, 10, :due}]
    def wants(:nxt, %{gate: gate}), do: [{:send, gate, :blocked}, {:next, :go}]
    def wants(_, _), do: []
  end

  defmodule DualDue do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:arm, :idle, m), do: {:next, :wait, m}
    def turn(:first, :wait, m), do: {:next, :mid, m}
    def turn(:second, _state, m), do: {:next, :leaked, m}

    @impl true
    def wants(:wait, _), do: [{:after, :a, 50, :first}, {:after, :b, 50, :second}]
    def wants(:mid, _), do: [{:cancel, :b}]
    def wants(_, _), do: []
  end

  setup do
    Process.flag(:trap_exit, true)
    dest = :"sync_dest_#{System.unique_integer([:positive])}"
    true = Process.register(self(), dest)

    on_exit(fn ->
      if Process.whereis(dest) == self(), do: Process.unregister(dest)
    end)

    %{
      dest: dest,
      store: ETS.new(),
      name: :"sync_#{System.unique_integer([:positive])}",
      id: {:machine, System.unique_integer([:positive])}
    }
  end

  defp start!(store, id, module, args, name, extra) do
    assert {:ok, pid} =
             Durable.start_link(store, id, module, args, Keyword.put(extra, :name, name))

    pid
  end

  test "sync_clock samples unix_ms once; later jump cannot pull a future timer", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, agent} = Agent.start_link(fn -> {0, 0} end)
    pid = start!(store, id, JumpWait, [], name, clock: {JumpAfterFirst, agent})
    assert :wait = Crank.Server.turn(pid, :arm)
    Agent.update(agent, fn {now, _n} -> {now, 0} end)
    assert :ok = Crank.Server.sync_clock(pid)
    assert {_now, 1} = Agent.get(agent, & &1)
    assert Crank.Server.reading(pid) == :wait
    assert {:ok, _, %{state: :wait}, pending} = Store.load(store, id)
    assert Enum.any?(pending, &match?(%{want: {:after, 60_000, :soon}}, &1))
    assert Enum.any?(pending, &match?(%{want: {:after, :later, 5_000, :later}}, &1))
    :ok = Crank.Server.stop(pid)
  end

  test "counting clock: exactly one unix_ms per sync_clock after reset", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, manual} = Manual.start_link(0)
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    clock = {CountClock, {{Manual, manual}, counter}}
    pid = start!(store, id, Wait, [], name, clock: clock)
    assert :waiting = Crank.Server.turn(pid, :arm)
    Agent.update(counter, fn _ -> 0 end)
    Manual.advance(manual, 5)
    assert :ok = Crank.Server.sync_clock(pid)
    assert Agent.get(counter, & &1) == 1
    assert Crank.Server.reading(pid) == :expired
    :ok = Crank.Server.stop(pid)
  end

  test "due then 0ms then :next all complete before the same sync_clock reply", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, manual} = Manual.start_link(0)
    pid = start!(store, id, Chain, [], name, clock: manual)
    assert :wait = Crank.Server.turn(pid, :arm)
    Manual.set(manual, 50)
    assert :ok = Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :done
    assert {:ok, _, %{state: :done}, leftover} = Store.load(store, id)
    assert Enum.any?(leftover, &match?(%{want: {:after, :later, 5_000, :later}}, &1))
    refute Enum.any?(leftover, &match?(%{want: {:after, 50, :due}}, &1))
    refute Enum.any?(leftover, &match?(%{want: {:after, 0, :zero}}, &1))
    refute Enum.any?(leftover, &match?(%{want: {:next, :go}}, &1))
    :ok = Crank.Server.stop(pid)
  end

  test "first due turn cancels the sibling timer which must not deliver", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, manual} = Manual.start_link(0)
    pid = start!(store, id, DualDue, [], name, clock: manual)
    assert :wait = Crank.Server.turn(pid, :arm)
    Manual.advance(manual, 50)
    assert :ok = Crank.Server.sync_clock(pid)
    Process.sleep(20)
    assert Crank.Server.reading(pid) == :mid
    assert {:ok, _, %{state: :mid}, leftover} = Store.load(store, id)
    refute Enum.any?(leftover, &match?(%{want: {:after, :b, 50, :second}}, &1))
    :ok = Crank.Server.stop(pid)
  end

  test "Manual future timer does not fire on wall time, only after set + sync", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, manual} = Manual.start_link(0)
    pid = start!(store, id, Wait, [], name, clock: manual)
    assert :waiting = Crank.Server.turn(pid, :arm)
    {_state, data} = :sys.get_state(pid)
    assert data.armed == %{anonymous: nil, named: %{}}

    native_name = :"native_#{name}"
    native = start!(ETS.new(), {:native, id}, Wait, [], native_name, [])
    assert :waiting = Crank.Server.turn(native, :arm)

    Process.sleep(20)
    assert Crank.Server.reading(pid) == :waiting
    assert Crank.Server.reading(native) == :expired
    assert :ok = Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :waiting
    Manual.advance(manual, 5)
    assert :ok = Crank.Server.sync_clock(pid)
    assert Crank.Server.reading(pid) == :expired
    :ok = Crank.Server.stop(pid)
    :ok = Crank.Server.stop(native)
  end

  test "blocked due callback: no sync_clock reply until :next is consumed", %{
    store: store,
    id: id,
    name: name,
    dest: dest
  } do
    {:ok, manual} = Manual.start_link(0)
    pid = start!(store, id, BlockDue, dest, name, clock: manual)
    assert :wait = Crank.Server.turn(pid, :arm)
    Manual.set(manual, 10)
    task = Task.async(fn -> Crank.Server.sync_clock(pid) end)
    assert_receive :blocked
    assert Task.yield(task, 100) == nil
    assert {:ok, _, %{state: :nxt}, pending} = Store.load(store, id)
    assert Enum.any?(pending, &match?(%{want: {:next, :go}}, &1))
    send(pid, :continue)
    assert {:ok, :ok} = Task.yield(task, 1_000)
    assert {:ok, _, %{state: :done}, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end
end
