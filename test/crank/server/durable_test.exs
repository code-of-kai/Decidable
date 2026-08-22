defmodule Crank.Server.DurableTest do
  use ExUnit.Case, async: true

  alias Crank.Clock.Manual
  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.Durable
  alias Crank.Server.Durable.Adapter
  alias Crank.Server.Durable.Child

  defmodule Door do
    use Crank

    @impl true
    def start(_), do: {:ok, :locked, %{}}

    @impl true
    def turn(:unlock, :locked, memory), do: {:next, :unlocked, memory}
    def turn(:lock, :unlocked, memory), do: {:next, :locked, memory}
  end

  defmodule CreateSend do
    use Crank

    @impl true
    def start(dest), do: {:ok, :idle, %{dest: dest}}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(:idle, %{dest: dest}), do: [{:send, dest, :created}]
    def wants(_, _), do: []
  end

  defmodule OffProbe do
    use Crank

    @impl true
    def start(parent) do
      send(parent, :machine_start)
      {:ok, :idle, %{parent: parent}}
    end

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(_state, %{parent: parent}) do
      send(parent, :machine_wants)
      []
    end
  end

  defmodule StopStart do
    use Crank

    @impl true
    def start(_), do: {:stop, :nope}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule BadStart do
    use Crank

    @impl true
    def start(_), do: :oops

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule FixedNative do
    def unix_ms(_), do: 0
    def monotonic(_), do: 0
  end

  defmodule NativeFire do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:tick, :idle, memory), do: {:next, :done, memory}

    @impl true
    def wants(_, _), do: []

    @impl true
    def reading(state, _), do: state
  end

  defmodule Ticker do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{n: 0}}

    @impl true
    def turn(:tick, :idle, %{n: n}), do: {:next, :idle, %{n: n + 1}}
    def turn(:go, :idle, memory), do: {:next, :done, memory}

    @impl true
    def wants(:idle, %{n: 0}), do: [{:after, 10, :tick}]
    def wants(:idle, %{n: 1}), do: [{:next, :go}]
    def wants(_, _), do: []

    @impl true
    def reading(_state, %{n: n}), do: n
  end

  defmodule Halt do
    use Crank

    @impl true
    def start(_), do: {:ok, :live, %{}}

    @impl true
    def turn(:halt, :live, memory), do: {:stop, :boom, memory}
    def turn(:unlock, :live, memory), do: {:next, :gone, memory}
  end

  defmodule BoomClock do
    def unix_ms(_), do: raise("clock sampled")
    def monotonic(_), do: raise("clock sampled")
  end

  defmodule BlockLoad do
    defstruct [:parent, :inner]

    def load(%{parent: parent, inner: inner}, id) do
      send(parent, {:load, id, self()})

      receive do
        :proceed -> Store.ETS.load(inner, id)
      after
        5_000 -> {:error, :block_timeout}
      end
    end

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule SpyLoad do
    defstruct [:parent, :inner]

    def load(%{parent: parent, inner: inner}, id) do
      send(parent, {:challenger_load, id})
      Store.ETS.load(inner, id)
    end

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule AlwaysMissing do
    defstruct [:inner]

    def load(_store, _id), do: :not_found

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule DiskError do
    defstruct []
    def load(_store, _id), do: {:error, :disk}
    def commit(_store, _id, _expected, _snapshot, _pending), do: {:error, :disk}
  end

  defmodule LoadGate do
    defstruct [:inner, :parent, :loads]

    def load(%{inner: inner, parent: parent, loads: loads}, id) do
      n = Agent.get_and_update(loads, fn n -> {n, n + 1} end)
      send(parent, {:load, n})

      if n > 0 do
        {:error, :reload_forbidden}
      else
        Store.ETS.load(inner, id)
      end
    end

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule BoomTurn do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:boom, :idle, _memory), do: raise("turn boom")
  end

  defmodule BoomReading do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:go, :idle, memory), do: {:next, :hot, memory}

    @impl true
    def reading(:hot, _), do: raise("reading boom")
    def reading(state, _), do: state
  end

  defmodule PingDoor do
    use Crank

    @impl true
    def start(parent) do
      send(parent, :machine_start)
      {:ok, :locked, %{}}
    end

    @impl true
    def turn(:unlock, :locked, memory), do: {:next, :unlocked, memory}
  end

  defmodule OffBy do
    use Crank

    @impl true
    def start(reason), do: {:ok, :live, %{reason: reason}}

    @impl true
    def turn(:halt, :live, %{reason: reason} = memory), do: {:stop, reason, memory}
  end

  defmodule ReturnClock do
    def unix_ms(_), do: :not_integer
    def monotonic(_), do: :not_integer
  end

  defmodule FailAfterCreate do
    defstruct [:inner]

    def load(%{inner: inner}, id), do: Store.ETS.load(inner, id)

    def commit(%{inner: inner}, id, 0, snapshot, pending) do
      Store.ETS.commit(inner, id, 0, snapshot, pending)
    end

    def commit(_store, _id, _expected, _snapshot, _pending), do: {:error, :disk}
  end

  defmodule BoomThenHalt do
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:boom, :idle, _memory), do: raise("turn boom")
    def turn(:halt, :idle, memory), do: {:stop, :done, memory}
  end

  defmodule CountLoad do
    defstruct [:inner, :loads]

    def load(%{inner: inner, loads: loads}, id) do
      Agent.update(loads, &(&1 + 1))
      Store.ETS.load(inner, id)
    end

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule ConflictAfter do
    defstruct [:inner, :min_expected]

    def load(%{inner: inner}, id), do: Store.ETS.load(inner, id)

    def commit(%{min_expected: min}, id, expected, snapshot, pending)
        when is_integer(min) and expected >= min do
      _ = {id, snapshot, pending}
      {:error, :conflict}
    end

    def commit(%{inner: inner}, id, expected, snapshot, pending) do
      Store.ETS.commit(inner, id, expected, snapshot, pending)
    end
  end

  defmodule OrderStore do
    defstruct [:inner, :parent]

    def load(%{inner: inner}, id), do: Store.ETS.load(inner, id)

    def commit(%{inner: inner, parent: parent}, id, expected, snapshot, pending) do
      result = Store.ETS.commit(inner, id, expected, snapshot, pending)
      send(parent, {:commit, expected, result, Enum.map(pending, & &1.id)})
      result
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    dest = :"dest_#{System.unique_integer([:positive])}"
    true = Process.register(self(), dest)

    on_exit(fn ->
      if Process.whereis(dest) == self(), do: Process.unregister(dest)
    end)

    %{
      dest: dest,
      store: ETS.new(),
      name: :"dur_#{System.unique_integer([:positive])}",
      id: {:machine, System.unique_integer([:positive])}
    }
  end

  defp start!(store, id, module, args, name, extra \\ []) do
    assert {:ok, pid} =
             Durable.start_link(store, id, module, args, Keyword.put(extra, :name, name))

    pid
  end

  test "start_link requires :name and does not load without it", %{store: store, id: id} do
    assert {:error, {:crank_durable_name_required, ^id}} =
             Durable.start_link(store, id, Door, [], [])
  end

  test "rejects journal, id, and resource_limits", %{store: store, id: id, name: name} do
    assert_raise ArgumentError, ~r/journal/, fn ->
      Durable.start_link(store, id, Door, [], name: name, journal: :x)
    end

    assert_raise ArgumentError, ~r/:id/, fn ->
      Durable.start_link(store, id, Door, [], name: name, id: :x)
    end

    assert_raise ArgumentError, ~r/resource_limits/, fn ->
      Durable.start_link(store, id, Door, [], name: name, resource_limits: [])
    end

    assert_raise ArgumentError, ~r/shutdown/, fn ->
      Durable.start_link(store, id, Door, [], name: name, shutdown: 1)
    end

    assert_raise ArgumentError, ~r/restart/, fn ->
      Durable.start_link(store, id, Door, [], name: name, restart: :transient)
    end
  end

  test "public surface is only start_link/5 and child_spec/1" do
    exported = Enum.sort(Durable.__info__(:functions))
    assert exported == [child_spec: 1, start_link: 5]
    refute function_exported?(Durable, :start_supervised, 5)
    refute function_exported?(Durable, :resume, 2)
    refute function_exported?(Durable, :snapshot, 1)
    assert Durable.__info__(:macros) == []
  end

  test "child_spec id, transient restart, and shutdown default", %{
    store: store,
    id: id,
    name: name
  } do
    spec = Durable.child_spec({store, id, Door, [], [name: name]})
    assert spec.id == {Crank.Server.Durable, id}
    assert spec.restart == :transient
    assert spec.shutdown == 5_000
    assert spec.start == {Child, :start_link, [store, id, Door, [], [name: name]]}

    assert_raise ArgumentError, ~r/transient/, fn ->
      Durable.child_spec({store, id, Door, [], [name: name, restart: :permanent]})
    end

    spec = Durable.child_spec({store, id, Door, [], [name: name, shutdown: 1]})
    assert spec.shutdown == 1
    assert spec.restart == :transient

    spec =
      Durable.child_spec({store, id, Door, [], [name: name, restart: :transient, shutdown: 1]})

    assert spec.start == {Child, :start_link, [store, id, Door, [], [name: name]]}
  end

  test "local duplicate name is rejected before challenger Store.load", %{
    id: id,
    name: name
  } do
    inner = ETS.new()
    blocked = %BlockLoad{parent: self(), inner: inner}
    parent = self()

    starter =
      spawn(fn ->
        send(parent, {:starter, Durable.start_link(blocked, id, Door, [], name: name)})
      end)

    assert_receive {:load, ^id, loader}
    spy = %SpyLoad{parent: self(), inner: ETS.new()}

    assert {:error, {:already_started, _pid}} =
             Durable.start_link(spy, {:other, 1}, Door, [], name: name)

    refute_received {:challenger_load, _}
    send(loader, :proceed)
    assert_receive {:starter, {:ok, pid}}
    assert Process.alive?(pid)
    Process.exit(starter, :kill)
    :ok = Crank.Server.stop(pid)
  end

  test "Registry via duplicate name is rejected before challenger Store.load", %{id: id} do
    {:ok, _} = Registry.start_link(keys: :unique, name: __MODULE__.Reg)
    via = {:via, Registry, {__MODULE__.Reg, id}}
    inner = ETS.new()
    blocked = %BlockLoad{parent: self(), inner: inner}
    parent = self()

    spawn(fn ->
      send(parent, {:starter, Durable.start_link(blocked, id, Door, [], name: via)})
    end)

    assert_receive {:load, ^id, loader}
    spy = %SpyLoad{parent: self(), inner: ETS.new()}

    assert {:error, {:already_started, _pid}} =
             Durable.start_link(spy, {:other, 2}, Door, [], name: via)

    refute_received {:challenger_load, _}
    send(loader, :proceed)
    assert_receive {:starter, {:ok, pid}}
    :ok = Crank.Server.stop(pid)
  end

  test "create drains immediate send before start_link acknowledgement", %{
    store: store,
    id: id,
    name: name,
    dest: dest
  } do
    handler = attach_start(CreateSend)
    pid = start!(store, id, CreateSend, dest, name)
    assert_received :created
    assert {:ok, 2, _snap, []} = Store.load(store, id)
    assert_received {:start_tel, %{module: CreateSend}}
    assert Crank.Server.reading(pid) == :idle
    :ok = Crank.Server.stop(pid)
    :telemetry.detach(handler)
  end

  test "running resume drains leftover immediate before acknowledgement", %{
    store: store,
    id: id,
    name: name,
    dest: dest
  } do
    want = {:send, dest, :resumed}
    snap = Store.snapshot!(Crank.snapshot(Crank.new(Door)))

    intent = %{
      id: Journal.effect_id(id, 0, want),
      want: want,
      due_at: nil,
      delivery: :at_least_once
    }

    assert {:ok, 1} = Store.commit(store, id, 0, snap, [intent])

    handler = attach_resume(Door)
    pid = start!(store, id, Door, [], name)
    assert_received :resumed
    assert {:ok, _v, _snap, []} = Store.load(store, id)
    assert_received {:resume_tel, %{module: Door}}
    assert Crank.Server.reading(pid) == :locked
    :ok = Crank.Server.stop(pid)
    :telemetry.detach(handler)
  end

  test "off recovery drains residual send, calls no machine or Clock, returns :ignore", %{
    store: store,
    id: id,
    name: name,
    dest: dest
  } do
    parent = self()
    want = {:send, dest, :off_send}

    snap = %{
      module: OffProbe,
      state: :idle,
      memory: %{},
      visit_seq: 0,
      engine: {:off, :done}
    }

    intent = %{
      id: Journal.effect_id(id, 0, want),
      want: want,
      due_at: nil,
      delivery: :at_least_once
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [intent])

    {h1, h2} = attach_lifecycle(OffProbe)

    assert :ignore =
             Durable.start_link(store, id, OffProbe, parent, name: name, clock: {BoomClock, nil})

    assert_received :off_send
    refute_received :machine_start
    refute_received :machine_wants
    refute_received {:start_tel, _}
    refute_received {:resume_tel, _}
    assert {:ok, _v, %{engine: {:off, :done}}, []} = Store.load(store, id)
    :telemetry.detach(h1)
    :telemetry.detach(h2)
  end

  test "instantiate {:stop, reason} is a visible start error, not :ignore", %{
    store: store,
    id: id,
    name: name
  } do
    assert {:error, {:crank_durable_start_stopped, ^id, :nope}} =
             Durable.start_link(store, id, StopStart, [], name: name)
  end

  test "instantiate tagged error is crank_durable_start_error", %{
    store: store,
    id: id,
    name: name
  } do
    assert {:error, {:crank_durable_start_error, ^id, {:invalid_start_result, :oops}}} =
             Durable.start_link(store, id, BadStart, [], name: name)
  end

  test "direct start_link keeps initial CAS conflict; wrapper maps only that to :ignore", %{
    id: id,
    name: name
  } do
    inner = ETS.new()
    store = %AlwaysMissing{inner: inner}
    pid = start!(store, id, Door, [], name)
    other = :"other_#{System.unique_integer([:positive])}"

    assert {:error, {:shutdown, {:crank_store_conflict, ^id, 0}}} =
             Durable.start_link(store, id, Door, [], name: other)

    assert :ignore = Child.start_link(store, id, Door, [], name: other)

    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, {:disk, id}, Door, [], [name: :"disk_#{name}"]})

    disk_spec = %{
      spec
      | id: {Durable, {:disk, id}},
        start:
          {Child, :start_link, [%DiskError{}, {:disk, id}, Door, [], [name: :"disk_#{name}"]]}
    }

    assert {:error, {{:crank_store_error, {:disk, ^id}, :disk}, _}} =
             Supervisor.start_child(sup, disk_spec)

    conflict_spec = %{
      Durable.child_spec({store, id, Door, [], [name: other]})
      | id: {Durable, {:challenger, id}}
    }

    assert {:ok, :undefined} = Supervisor.start_child(sup, conflict_spec)

    assert {_, :undefined, :worker, _} =
             List.keyfind(Supervisor.which_children(sup), {Durable, {:challenger, id}}, 0)

    :ok = Crank.Server.stop(pid)
    Supervisor.stop(sup)
  end

  test "generic store error stays visible on direct start_link", %{id: id, name: name} do
    assert {:error, {:crank_store_error, ^id, :disk}} =
             Durable.start_link(%DiskError{}, id, Door, [], name: name)
  end

  test "module mismatch is a bare abnormal reason", %{store: store, id: id, name: name} do
    snap = Store.snapshot!(Crank.snapshot(Crank.new(Door)))
    assert {:ok, 1} = Store.commit(store, id, 0, snap, [])

    assert {:error, {:crank_durable_module_mismatch, ^id, Door, CreateSend}} =
             Durable.start_link(store, id, CreateSend, :none, name: name)
  end

  test "ALO create-send dispatches before completion CAS and ends at version 2", %{
    id: id,
    name: name,
    dest: dest
  } do
    store = %OrderStore{inner: ETS.new(), parent: self()}
    pid = start!(store, id, CreateSend, dest, name)
    assert_receive {:commit, 0, {:ok, 1}, [_send_id]}

    receive do
      :created -> :ok
      {:commit, 1, _, _} -> flunk("ALO completion CAS before dispatch")
    after
      100 -> flunk("missing ALO dispatch")
    end

    assert_receive {:commit, 1, {:ok, 2}, []}
    assert {:ok, 2, _snap, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  test "AMO create-send claims before dispatch and ends at version 2", %{
    id: id,
    name: name,
    dest: dest
  } do
    store = %OrderStore{inner: ETS.new(), parent: self()}
    pid = start!(store, id, CreateSend, dest, name, delivery: :at_most_once)
    assert_receive {:commit, 0, {:ok, 1}, [_send_id]}

    receive do
      {:commit, 1, {:ok, 2}, []} -> :ok
      :created -> flunk("AMO dispatch before claim CAS")
    after
      100 -> flunk("missing AMO claim CAS")
    end

    assert_receive :created
    assert {:ok, 2, _snap, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  test "turn CASes without reloading and replies the reading", %{
    id: id,
    name: name
  } do
    store = %OrderStore{inner: ETS.new(), parent: self()}
    pid = start!(store, id, Door, [], name)
    assert_receive {:commit, 0, {:ok, 1}, []}
    assert :unlocked = Crank.Server.turn(pid, :unlock)
    assert_receive {:commit, 1, {:ok, 2}, []}
    refute_received {:commit, _, _, _}
    assert {:ok, 2, %{state: :unlocked, visit_seq: 1}, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  test "domain off persists the reason and stops OTP :normal", %{
    store: store,
    id: id,
    name: name
  } do
    pid = start!(store, id, Halt, [], name)
    ref = Process.monitor(pid)
    assert {:live, {:off, :boom}} = Crank.Server.turn_with_engine(pid, :halt)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert {:ok, _v, %{engine: {:off, :boom}, state: :live}, []} = Store.load(store, id)
  end

  test "administrative stop is a pause: row stays running", %{
    store: store,
    id: id,
    name: name
  } do
    pid = start!(store, id, Door, [], name)
    ref = Process.monitor(pid)
    assert :ok = Crank.Server.stop(pid, :normal)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert {:ok, 1, %{engine: :running, state: :locked}, []} = Store.load(store, id)
  end

  test "sync_clock uses one fixed now; due tick then newly minted :next run before :ok", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, clock} = Manual.start_link(0)
    pid = start!(store, id, Ticker, [], name, clock: clock)
    assert 0 = Crank.Server.reading(pid)
    assert :ok = Crank.Server.sync_clock(pid)
    assert 0 = Crank.Server.reading(pid)
    :ok = Manual.set(clock, 10)
    assert :ok = Crank.Server.sync_clock(pid)
    assert 1 = Crank.Server.reading(pid)
    assert {:ok, _v, %{state: :done, memory: %{n: 1}}, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  test "turn never reloads: load after init is forbidden and still CASes", %{
    id: id,
    name: name
  } do
    inner = ETS.new()
    {:ok, loads} = Agent.start_link(fn -> 0 end)
    store = %LoadGate{inner: inner, parent: self(), loads: loads}
    pid = start!(store, id, Door, [], name)
    assert_receive {:load, 0}
    assert :unlocked = Crank.Server.turn(pid, :unlock)
    refute_received {:load, _}
    assert {:ok, 2, %{state: :unlocked, visit_seq: 1}, []} = Store.load(inner, id)
    :ok = Crank.Server.stop(pid)
  end

  test "empty pending off recovery is :ignore with no machine or Clock", %{
    store: store,
    id: id,
    name: name
  } do
    parent = self()

    snap = %{
      module: OffProbe,
      state: :idle,
      memory: %{},
      visit_seq: 0,
      engine: {:off, :quiet}
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [])
    {h1, h2} = attach_lifecycle(OffProbe)

    assert :ignore =
             Durable.start_link(store, id, OffProbe, parent, name: name, clock: {BoomClock, nil})

    refute_received :machine_start
    refute_received :machine_wants
    refute_received {:start_tel, _}
    refute_received {:resume_tel, _}
    assert {:ok, 1, %{engine: {:off, :quiet}}, []} = Store.load(store, id)
    :telemetry.detach(h1)
    :telemetry.detach(h2)
  end

  test "turn callback failure is abnormal, emits exception, and does not CAS", %{
    store: store,
    id: id,
    name: name
  } do
    handler = attach_filtered([:crank, :exception], BoomTurn, :exc_tel)
    pid = start!(store, id, BoomTurn, [], name)
    ref = Process.monitor(pid)

    catch_exit do
      Crank.Server.turn(pid, :boom)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid,
                    {:crank_durable_callback_failure, ^id, :turn, :error, %RuntimeError{}}}

    assert_received {:exc_tel, %{module: BoomTurn, event: :boom, kind: :error}}
    assert {:ok, 1, %{state: :idle, engine: :running}, []} = Store.load(store, id)
    :telemetry.detach(handler)
  end

  test "reading failure is pre-CAS, emits no exception, and is abnormal", %{
    store: store,
    id: id,
    name: name
  } do
    handler = attach_filtered([:crank, :exception], BoomReading, :exc_tel)
    pid = start!(store, id, BoomReading, [], name)
    ref = Process.monitor(pid)

    catch_exit do
      Crank.Server.turn(pid, :go)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid,
                    {:crank_durable_callback_failure, ^id, :reading, :error, %RuntimeError{}}}

    refute_received {:exc_tel, _}
    assert {:ok, 1, %{state: :idle, engine: :running, visit_seq: 0}, []} = Store.load(store, id)
    :telemetry.detach(handler)
  end

  test "clock non-integer return is callback_failure kind :return", %{
    store: store,
    id: id,
    name: name
  } do
    assert {:error, {:crank_durable_callback_failure, ^id, :clock, :return, :not_integer}} =
             Durable.start_link(store, id, Door, [], name: name, clock: {ReturnClock, nil})

    assert is_nil(Process.whereis(name))
  end

  test "loaded running hydrates a non-start snapshot and never calls start/1", %{
    store: store,
    id: id,
    name: name
  } do
    parent = self()

    snap = %{
      module: PingDoor,
      state: :unlocked,
      memory: %{},
      visit_seq: 1,
      engine: :running
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [])
    pid = start!(store, id, PingDoor, parent, name)
    refute_received :machine_start
    assert Crank.Server.reading(pid) == :unlocked
    :ok = Crank.Server.stop(pid)
    assert is_nil(Process.whereis(name))
  end

  test "local name is released after off :ignore so it can start again", %{
    store: store,
    id: id,
    name: name
  } do
    snap = %{
      module: OffProbe,
      state: :idle,
      memory: %{},
      visit_seq: 0,
      engine: {:off, :done}
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [])
    assert :ignore = Durable.start_link(store, id, OffProbe, self(), name: name)
    assert is_nil(Process.whereis(name))
    assert {:ok, pid} = Durable.start_link(ETS.new(), {:fresh, id}, Door, [], name: name)
    :ok = Crank.Server.stop(pid)
    assert is_nil(Process.whereis(name))
  end

  test "domain off reasons all OTP-stop :normal and transient does not restart", %{
    store: store
  } do
    Enum.each([:normal, :shutdown, {:shutdown, :x}, :boom], fn reason ->
      id = {:off, reason, System.unique_integer([:positive])}
      name = :"off_#{System.unique_integer([:positive])}"
      pid = start!(store, id, OffBy, reason, name)
      ref = Process.monitor(pid)
      assert {:live, {:off, ^reason}} = Crank.Server.turn_with_engine(pid, :halt)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert {:ok, _v, %{engine: {:off, ^reason}}, []} = Store.load(store, id)
    end)

    Enum.each([:normal, :shutdown, {:shutdown, :x}, :boom], fn reason ->
      id = {:tr, reason, System.unique_integer([:positive])}
      name = :"tr_#{System.unique_integer([:positive])}"
      {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
      spec = Durable.child_spec({store, id, OffBy, reason, [name: name]})
      child_id = spec.id
      {:ok, pid} = Supervisor.start_child(sup, spec)
      ref = Process.monitor(pid)
      assert {:live, {:off, ^reason}} = Crank.Server.turn_with_engine(pid, :halt)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert [{^child_id, :undefined, :worker, _}] = Supervisor.which_children(sup)
      Supervisor.stop(sup)
    end)
  end

  test "supervised turn failure restarts, reacquires name, row unchanged", %{
    store: store,
    id: id,
    name: name
  } do
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, BoomTurn, [], [name: name]})
    child_id = spec.id
    {:ok, pid} = Supervisor.start_child(sup, spec)
    assert {:ok, 1, %{state: :idle, engine: :running}, []} = Store.load(store, id)
    ref = Process.monitor(pid)

    catch_exit do
      Crank.Server.turn(pid, :boom)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid,
                    {:crank_durable_callback_failure, ^id, :turn, :error, %RuntimeError{}}}

    new_pid = await_child(sup, child_id, pid)
    assert Process.whereis(name) == new_pid
    assert {:ok, 1, %{state: :idle, engine: :running}, []} = Store.load(store, id)
    Supervisor.stop(sup)
  end

  test "supervised generic store error on turn restarts with row unchanged", %{
    id: id,
    name: name
  } do
    inner = ETS.new()
    store = %FailAfterCreate{inner: inner}
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, Door, [], [name: name]})
    child_id = spec.id
    {:ok, pid} = Supervisor.start_child(sup, spec)
    assert {:ok, 1, %{state: :locked, engine: :running}, []} = Store.load(inner, id)
    ref = Process.monitor(pid)

    catch_exit do
      Crank.Server.turn(pid, :unlock)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, {:crank_store_error, ^id, :disk}}
    new_pid = await_child(sup, child_id, pid)
    assert Process.whereis(name) == new_pid
    assert {:ok, 1, %{state: :locked, engine: :running, visit_seq: 0}, []} = Store.load(inner, id)
    Supervisor.stop(sup)
  end

  test "runtime CAS conflict does not restart; child is :undefined", %{id: id, name: name} do
    inner = ETS.new()
    store = %ConflictAfter{inner: inner, min_expected: 1}
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, Door, [], [name: name]})
    child_id = spec.id
    {:ok, pid} = Supervisor.start_child(sup, spec)
    ref = Process.monitor(pid)
    handler = attach_filtered([:crank, :transition], Door, :trans_tel)

    catch_exit do
      Crank.Server.turn(pid, :unlock)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:crank_store_conflict, ^id, 1}}}
    refute_received {:trans_tel, _}

    assert [{^child_id, :undefined, :worker, _}] = Supervisor.which_children(sup)
    assert is_nil(Process.whereis(name))
    assert {:ok, 1, %{state: :locked, engine: :running, visit_seq: 0}, []} = Store.load(inner, id)
    :telemetry.detach(handler)
    Supervisor.stop(sup)
  end

  test "initial off child_spec is ignored: {:ok, :undefined} and name free", %{
    store: store,
    id: id,
    name: name
  } do
    snap = %{
      module: OffProbe,
      state: :idle,
      memory: %{},
      visit_seq: 0,
      engine: {:off, :done}
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [])
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, OffProbe, self(), [name: name]})
    child_id = spec.id
    assert {:ok, :undefined} = Supervisor.start_child(sup, spec)
    assert [{^child_id, :undefined, :worker, _}] = Supervisor.which_children(sup)
    assert is_nil(Process.whereis(name))
    Supervisor.stop(sup)
  end

  test "one supervised machine: turn failure restarts with load 1→2; domain-off then leaves load at 2",
       %{id: id, name: name} do
    inner = ETS.new()
    {:ok, loads} = Agent.start_link(fn -> 0 end)
    store = %CountLoad{inner: inner, loads: loads}
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, BoomThenHalt, [], [name: name]})
    child_id = spec.id
    {:ok, pid} = Supervisor.start_child(sup, spec)
    assert Agent.get(loads, & &1) == 1
    assert {:ok, 1, %{state: :idle, engine: :running}, []} = Store.load(inner, id)
    ref = Process.monitor(pid)

    catch_exit do
      Crank.Server.turn(pid, :boom)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid,
                    {:crank_durable_callback_failure, ^id, :turn, :error, %RuntimeError{}}}

    new_pid = await_child(sup, child_id, pid)
    assert Process.whereis(name) == new_pid
    assert Agent.get(loads, & &1) == 2
    assert {:ok, 1, %{state: :idle, engine: :running}, []} = Store.load(inner, id)

    ref2 = Process.monitor(new_pid)
    assert {:idle, {:off, :done}} = Crank.Server.turn_with_engine(new_pid, :halt)
    assert_receive {:DOWN, ^ref2, :process, ^new_pid, :normal}
    assert [{^child_id, :undefined, :worker, _}] = Supervisor.which_children(sup)
    assert Agent.get(loads, & &1) == 2
    assert {:ok, 2, %{engine: {:off, :done}, state: :idle}, []} = Store.load(inner, id)
    assert is_nil(Process.whereis(name))
    assert {:ok, reused} = Durable.start_link(ETS.new(), {:reuse, id}, Door, [], name: name)
    :ok = Crank.Server.stop(reused)
    Supervisor.stop(sup)
  end

  test "preseeded CAS-conflict challenger is ignored with no start telemetry", %{
    id: id,
    name: name
  } do
    inner = ETS.new()
    snap = Store.snapshot!(Crank.snapshot(Crank.new(Door)))
    assert {:ok, 1} = Store.commit(inner, id, 0, snap, [])
    store = %AlwaysMissing{inner: inner}
    handler = attach_start(Door)
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    spec = Durable.child_spec({store, id, Door, [], [name: name]})
    child_id = spec.id
    assert {:ok, :undefined} = Supervisor.start_child(sup, spec)
    assert [{^child_id, :undefined, :worker, _}] = Supervisor.which_children(sup)
    refute_received {:start_tel, _}
    assert {:ok, 1, ^snap, []} = Store.load(inner, id)
    assert is_nil(Process.whereis(name))
    assert {:ok, pid} = Durable.start_link(ETS.new(), {:fresh, id}, Door, [], name: name)
    :ok = Crank.Server.stop(pid)
    Supervisor.stop(sup)
    :telemetry.detach(handler)
  end

  defp await_child(sup, child_id, old_pid) do
    Enum.find_value(1..50, fn _ ->
      case List.keyfind(Supervisor.which_children(sup), child_id, 0) do
        {^child_id, pid, :worker, _} when is_pid(pid) and pid != old_pid ->
          pid

        _other ->
          Process.sleep(10)
          nil
      end
    end) || flunk("child #{inspect(child_id)} did not restart")
  end

  test "absent timer id on live Adapter data is keep_state_and_data", %{
    store: store,
    id: id,
    name: name
  } do
    pid = start!(store, id, Door, [], name)
    {state, data} = :sys.get_state(pid)
    missing = {id, :absent, :timer}

    assert :keep_state_and_data =
             Adapter.handle_event(
               :state_timeout,
               {:crank_effect, missing, :unlock},
               state,
               data
             )

    assert Process.alive?(pid)
    assert {:ok, 1, %{state: :locked, engine: :running}, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  test "hydrate of a future Native timer re-arms and fires without sync_clock", %{
    store: store,
    id: id,
    name: name
  } do
    snap = %{
      module: NativeFire,
      state: :idle,
      memory: %{},
      visit_seq: 0,
      engine: :running
    }

    want = {:after, 30, :tick}

    intent = %{
      id: Journal.effect_id(id, 0, want),
      want: want,
      due_at: 30,
      delivery: :on_transition
    }

    assert {:ok, 1} = Store.commit(store, id, 0, Store.snapshot!(snap), [intent])
    pid = start!(store, id, NativeFire, [], name, clock: {FixedNative, nil})
    {_state, data} = :sys.get_state(pid)
    assert data.armed.anonymous === intent.id
    assert eventually(fn -> Crank.Server.reading(pid) == :done end, 1_000)

    assert {:ok, 2, %{state: :done, visit_seq: 1}, []} = Store.load(store, id)
    :ok = Crank.Server.stop(pid)
  end

  defp eventually(fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(5)
        do_eventually(fun, deadline)
      else
        false
      end
    end
  end

  defp attach_start(module), do: attach_filtered([:crank, :start], module, :start_tel)
  defp attach_resume(module), do: attach_filtered([:crank, :resume], module, :resume_tel)

  defp attach_lifecycle(module) do
    h1 = attach_start(module)
    h2 = attach_resume(module)
    {h1, h2}
  end

  defp attach_filtered(event, module, tag) do
    parent = self()
    handler = "#{tag}-#{inspect(parent)}-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :telemetry.attach(
      handler,
      event,
      fn _, _, metadata, _ ->
        if metadata.module == module, do: send(parent, {tag, metadata})
      end,
      nil
    )

    handler
  end
end
