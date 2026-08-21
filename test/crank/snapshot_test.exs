defmodule Crank.SnapshotTest do
  use ExUnit.Case, async: true

  alias Crank.Examples.Door
  alias Crank.Journal
  alias Crank.Recovery.Snapshot.ETS
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS, as: StoreETS
  alias Crank.Snapshot

  defmodule RaiseWants do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{}}
    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
    @impl true
    def wants(_state, _memory), do: raise("wants boom")
  end

  defmodule ThrowWants do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{}}
    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
    @impl true
    def wants(_state, _memory), do: throw(:wants_throw)
  end

  defmodule ExitWants do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{}}
    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
    @impl true
    def wants(_state, _memory), do: exit(:wants_exit)
  end

  defmodule RawDump do
    @moduledoc false
    @behaviour Crank.Snapshot
    @impl true
    def dump(_machine), do: {1, %{}}
    @impl true
    def load(_dumped), do: {:ok, :not_a_machine}
  end

  defmodule ForgedLoad do
    @moduledoc false
    @behaviour Crank.Snapshot
    @impl true
    def dump(_machine), do: {:error, :unused}
    @impl true
    def load({_version, machine}), do: {:ok, machine}
  end

  defmodule TaggedCodec do
    @moduledoc false
    @behaviour Crank.Snapshot
    @impl true
    def dump(_machine), do: {:ok, {1, %{accepted: true}}}
    @impl true
    def load(_dumped), do: {:ok, Crank.new(Door)}
  end

  describe "Plain dump/load round trip" do
    test "dump then load reproduces a machine that satisfies the wants invariant" do
      original =
        Crank.Examples.VendingMachine
        |> Crank.new(price: 75)
        |> Crank.turn({:coin, 25})
        |> Crank.turn({:coin, 50})

      assert {:ok, dumped} = Snapshot.dump(original)
      assert {3, %{visit_seq: 1, state: :accepting, engine: :running}} = dumped

      assert {:ok, loaded} = Snapshot.load(dumped)
      assert loaded.module == original.module
      assert loaded.state == original.state
      assert loaded.memory == original.memory
      assert loaded.visit_seq == original.visit_seq
      assert loaded.wants == original.wants
      assert loaded.wants == loaded.module.wants(loaded.state, loaded.memory)
      assert loaded.wants == [{:after, 60_000, :timeout_refund}]

      continued_original = Crank.turn(original, {:select, "A3"})
      continued_loaded = Crank.turn(loaded, {:select, "A3"})
      assert continued_loaded.state == continued_original.state
      assert continued_loaded.visit_seq == continued_original.visit_seq
      assert continued_loaded.wants == continued_original.wants
    end

    test "a version-1 snapshot (no visit_seq) migrates and loads" do
      fixture = {1, %{module: Door, state: :unlocked, memory: %{}}}
      assert {:ok, loaded} = Snapshot.load(fixture)
      assert loaded.state == :unlocked
      assert loaded.visit_seq == 0
      assert loaded.engine == :running
      assert loaded.wants == []
    end

    test "a version-2 snapshot (no engine) migrates to :running" do
      fixture = {2, %{module: Door, state: :unlocked, memory: %{}, visit_seq: 1}}
      assert {:ok, loaded} = Snapshot.load(fixture)
      assert loaded.visit_seq == 1
      assert loaded.engine == :running
    end

    test "load/1 does not emit [:crank, :resume]" do
      ref = make_ref()
      parent = self()
      handler_id = "test-snapshot-load-#{inspect(ref)}"

      :telemetry.attach(
        handler_id,
        [:crank, :resume],
        fn event, measurements, metadata, _ ->
          if metadata.module == Door do
            send(parent, {ref, event, measurements, metadata})
          end
        end,
        nil
      )

      assert {:ok, dumped} = Door |> Crank.new() |> Crank.turn(:unlock) |> Snapshot.dump()
      assert {:ok, _} = Snapshot.load(dumped)
      refute_received {^ref, [:crank, :resume], _, %{module: Door}}

      :telemetry.detach(handler_id)
    end
  end

  describe "custom impl: migrate after a struct field is added" do
    defmodule Versioned do
      @behaviour Crank.Snapshot

      @impl true
      def dump(%Crank{} = machine) do
        {:ok,
         {2,
          %{
            module: machine.module,
            state: machine.state,
            memory: Map.put_new(machine.memory, :note, :present),
            visit_seq: machine.visit_seq
          }}}
      end

      def dump(other), do: {:error, {:invalid_machine, other}}

      @impl true
      def load({2, term}) do
        {:ok, Crank.resume(term)}
      end

      def load({1, term}) do
        with {:ok, v2} <- migrate(1, term) do
          load({2, v2})
        end
      end

      def load(other), do: {:error, {:invalid_snapshot, other}}

      @impl true
      def migrate(1, term) when is_map(term) do
        memory = Map.get(term, :memory, %{})

        {:ok,
         term
         |> Map.put(:memory, Map.put_new(memory, :note, :migrated))
         |> Map.put(:visit_seq, 0)}
      end

      def migrate(version, term), do: {:error, {:invalid_snapshot, {version, term}}}
    end

    test "a fixture snapshot at version N-1 loads after a memory field is added" do
      fixture = {1, %{module: Door, state: :locked, memory: %{}}}
      assert {:ok, v2} = Versioned.migrate(1, %{module: Door, state: :locked, memory: %{}})
      assert is_map(v2)
      refute match?({:ok, _}, v2)
      assert {:ok, loaded} = Snapshot.load(fixture, Versioned)
      assert loaded.memory.note == :migrated
      assert loaded.visit_seq == 0
      assert loaded.state == :locked
    end

    test "dump through the facade is tagged" do
      assert {:ok, {2, payload}} = Snapshot.dump(Crank.new(Door), Versioned)
      assert payload.memory.note == :present
    end
  end

  describe "Plain fail-closed dump/load" do
    test "dump and load are tagged errors, never FunctionClauseError" do
      assert {:error, {:invalid_machine, :nope}} = Snapshot.dump(:nope)
      assert {:error, {:invalid_snapshot, :nope}} = Snapshot.load(:nope)
      assert {:error, {:unsupported_version, 4}} = Snapshot.load({4, %{}})
    end

    test "v3 rejects extra keys, missing keys, negative visit, invalid engine, bad module" do
      good = %{module: Door, state: :locked, memory: %{}, visit_seq: 0, engine: :running}

      assert {:error, {:invalid_snapshot, %{noise: _}}} =
               Snapshot.load({3, Map.put(good, :noise, :x)})

      assert {:error, {:invalid_snapshot, _}} = Snapshot.load({3, Map.delete(good, :engine)})
      assert {:error, {:invalid_visit, -1}} = Snapshot.load({3, %{good | visit_seq: -1}})
      assert {:error, {:invalid_engine, :bogus}} = Snapshot.load({3, %{good | engine: :bogus}})
      assert {:error, {:invalid_module, "Door"}} = Snapshot.load({3, %{good | module: "Door"}})
      assert {:error, {:invalid_module, String}} = Snapshot.load({3, %{good | module: String}})
    end

    test "v1 migrates through v2 then v3; hybrid v1 payload is rejected" do
      v1 = %{module: Door, state: :unlocked, memory: %{}}
      assert {:ok, loaded} = Snapshot.load({1, v1})
      assert loaded.visit_seq == 0
      assert loaded.engine == :running

      hybrid = Map.put(v1, :engine, :running)
      assert {:error, {:invalid_snapshot, ^hybrid}} = Snapshot.load({1, hybrid})
    end

    test "dump rejects runtime handles with a path" do
      machine = %{Crank.new(Door) | memory: %{k: self()}}
      assert {:error, {:runtime_handle, [:memory, :k], pid}} = Snapshot.dump(machine)
      assert is_pid(pid)

      off = %{Crank.new(Door) | engine: {:off, self()}}
      assert {:error, {:runtime_handle, [:engine, :off], _}} = Snapshot.dump(off)
    end

    test "dumped term round-trips through term_to_binary without handles" do
      assert {:ok, dumped} = Door |> Crank.new() |> Crank.turn(:unlock) |> Snapshot.dump()
      bin = :erlang.term_to_binary(dumped, [:deterministic])
      assert {:ok, loaded} = Snapshot.load(:erlang.binary_to_term(bin))
      assert loaded.state == :unlocked
    end

    test "improper lists are tagged path errors, not Enum.with_index crashes" do
      payload = %{
        module: Door,
        state: :locked,
        memory: %{xs: [1 | :tail]},
        visit_seq: 0,
        engine: :running
      }

      assert {:error, {:improper_list, [:memory, :xs, {:tail, 1}], :tail}} =
               Snapshot.load({3, payload})

      off = %{payload | memory: %{}, engine: {:off, [1 | :x]}}

      assert {:error, {:improper_list, [:engine, :off, {:tail, 1}], :x}} =
               Snapshot.load({3, off})
    end

    test "nested pid, port, ref, and fun handles are rejected, including map keys and off reason" do
      port = Port.open({:spawn, "true"}, [])

      try do
        fun = fn -> :ok end
        ref = make_ref()
        pid = self()

        table = [
          {%{k: pid}, [:memory, :k], pid},
          {%{pid => :v}, [:memory, {:key, pid}], pid},
          {%{inner: %{k: ref}}, [:memory, :inner, :k], ref},
          {%{k: fun}, [:memory, :k], fun},
          {%{k: port}, [:memory, :k], port}
        ]

        for {memory, path, handle} <- table do
          machine = %{Crank.new(Door) | memory: memory}
          assert {:error, {:runtime_handle, ^path, ^handle}} = Snapshot.dump(machine)

          payload = %{
            module: Door,
            state: :locked,
            memory: memory,
            visit_seq: 0,
            engine: :running
          }

          assert {:error, {:runtime_handle, ^path, ^handle}} = Snapshot.load({3, payload})
        end

        off = %{Crank.new(Door) | engine: {:off, pid}}
        assert {:error, {:runtime_handle, [:engine, :off], ^pid}} = Snapshot.dump(off)
      after
        if Port.info(port), do: Port.close(port)
      end
    end

    test "wants/2 raise, throw, and exit propagate unchanged" do
      payload = %{module: RaiseWants, state: :idle, memory: %{}, visit_seq: 0, engine: :running}

      assert_raise RuntimeError, "wants boom", fn ->
        Snapshot.load({3, payload})
      end

      throw_payload = %{payload | module: ThrowWants}
      assert :wants_throw == catch_throw(Snapshot.load({3, throw_payload}))

      exit_payload = %{payload | module: ExitWants}
      assert :wants_exit == catch_exit(Snapshot.load({3, exit_payload}))
    end

    test "facade rejects a raw dump and a non-machine load" do
      assert {:error, {:invalid_dump, {1, %{}}}} = Snapshot.dump(Crank.new(Door), RawDump)
      assert {:error, {:invalid_load, :not_a_machine}} = Snapshot.load({1, %{}}, RawDump)
    end

    test "forged Crank structs with missing or extra keys are invalid_machine, not a raise" do
      good = Crank.new(Door)

      for key <- [:module, :state, :memory, :engine, :visit_seq, :wants] do
        forged = :maps.remove(key, good)
        assert match?(%Crank{}, forged)
        assert {:error, {:invalid_machine, ^forged}} = Snapshot.dump(forged)
        assert {:error, {:invalid_machine, ^forged}} = Snapshot.dump(forged, TaggedCodec)
        assert {:error, {:invalid_machine, ^forged}} = Snapshot.load({1, forged}, ForgedLoad)
      end

      extra =
        good
        |> Map.from_struct()
        |> Map.put(:noise, :x)
        |> Map.put(:__struct__, Crank)

      assert match?(%Crank{}, extra)
      assert {:error, {:invalid_machine, ^extra}} = Snapshot.dump(extra)
      assert {:error, {:invalid_machine, ^extra}} = Snapshot.dump(extra, TaggedCodec)
      assert {:error, {:invalid_machine, ^extra}} = Snapshot.load({1, extra}, ForgedLoad)
    end

    test "facade rejects a tagged codec dump of a forged machine and a non-envelope load" do
      forged = :maps.remove(:module, Crank.new(Door))
      assert {:error, {:invalid_machine, ^forged}} = Snapshot.dump(forged, TaggedCodec)
      assert {:ok, {1, %{accepted: true}}} = Snapshot.dump(Crank.new(Door), TaggedCodec)
      assert {:error, {:invalid_snapshot, :garbage}} = Snapshot.load(:garbage, TaggedCodec)
      assert {:error, {:invalid_snapshot, {0, %{}}}} = Snapshot.load({0, %{}}, TaggedCodec)
      assert {:ok, %Crank{}} = Snapshot.load({1, :ignored}, TaggedCodec)
    end

    test "wrap_load rejects malformed custom-codec Crank structs" do
      good = Crank.new(Door)

      table = [
        %{good | module: "Door"},
        %{good | visit_seq: -1},
        %{good | engine: :bogus},
        %{good | wants: :nope},
        %{good | wants: [:x | :tail]}
      ]

      for forged <- table do
        assert match?(%Crank{}, forged)
        assert {:error, _} = Snapshot.dump(forged)
        assert {:error, _} = Snapshot.load({1, forged}, ForgedLoad)
      end

      assert {:error, {:invalid_module, "Door"}} =
               Snapshot.dump(%{good | module: "Door"})

      assert {:error, {:invalid_module, "Door"}} =
               Snapshot.load({1, %{good | module: "Door"}}, ForgedLoad)

      assert {:error, {:invalid_visit, -1}} = Snapshot.dump(%{good | visit_seq: -1})

      assert {:error, {:invalid_visit, -1}} =
               Snapshot.load({1, %{good | visit_seq: -1}}, ForgedLoad)

      assert {:error, {:invalid_engine, :bogus}} = Snapshot.dump(%{good | engine: :bogus})

      assert {:error, {:invalid_engine, :bogus}} =
               Snapshot.load({1, %{good | engine: :bogus}}, ForgedLoad)

      assert {:error, {:invalid_machine, %{wants: :nope}}} =
               Snapshot.dump(%{good | wants: :nope})

      assert {:error, {:invalid_machine, %{wants: :nope}}} =
               Snapshot.load({1, %{good | wants: :nope}}, ForgedLoad)
    end

    test "fresh BEAM loads a portable dump" do
      assert {:ok, dumped} = Door |> Crank.new() |> Crank.turn(:unlock) |> Snapshot.dump()
      encoded = dumped |> :erlang.term_to_binary([:deterministic]) |> Base.encode64()
      tmp = Path.join(System.tmp_dir(), "crank-snap-#{System.unique_integer([:positive])}.etf")

      script = """
      dumped = "#{encoded}" |> Base.decode64!() |> :erlang.binary_to_term()
      {:ok, loaded} = Crank.Snapshot.load(dumped)
      File.write!("#{tmp}", :erlang.term_to_binary(loaded.state))
      """

      paths = Path.wildcard(Path.join(File.cwd!(), "_build/test/lib/*/ebin"))
      args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

      try do
        {_, 0} = System.cmd("elixir", args)
        assert :erlang.binary_to_term(File.read!(tmp)) == :unlocked
      after
        File.rm(tmp)
      end
    end

    test "codec version stays 3 while Store CAS advances; pending is absent from dump" do
      machine = Crank.new(Door)
      assert {:ok, {3, payload}} = Snapshot.dump(machine)
      refute Map.has_key?(payload, :pending)
      refute Map.has_key?(payload, :wants)
      snap = Store.snapshot!(Crank.snapshot(machine))
      want = {:send, :mailbox, :y}

      intent = %{
        id: Journal.effect_id(:door, 0, want),
        want: want,
        due_at: nil,
        delivery: :at_least_once
      }

      store = StoreETS.new()
      assert {:ok, 1} = Store.commit(store, :door, 0, snap, [intent])
      assert {:ok, 1, ^snap, [^intent]} = Store.load(store, :door)
      assert {:ok, 2} = Store.commit(store, :door, 1, snap, [])
      assert {:ok, 2, ^snap, []} = Store.load(store, :door)
      assert {:ok, {3, ^payload}} = Snapshot.dump(machine)
    end
  end

  describe "ETS store" do
    test "put/get round-trips a dumped snapshot" do
      store = ETS.new()
      machine = Door |> Crank.new() |> Crank.turn(:unlock)
      assert {:ok, dumped} = Snapshot.dump(machine)

      assert :ok == ETS.put(store, :door_1, dumped)
      assert {:ok, ^dumped} = ETS.get(store, :door_1)
      assert :error == ETS.get(store, :missing)

      assert {:ok, loaded} = Snapshot.load(dumped)
      assert loaded.state == :unlocked
    end

    test "malformed row is invalid_row, not a crash" do
      store = ETS.new()
      row = {:door, :not_dumped}
      true = :ets.insert(store.table, row)
      assert {:error, {:invalid_row, ^row}} = ETS.get(store, :door)
    end

    test "put of a malformed dumped term is tagged, not a crash" do
      store = ETS.new()
      assert {:error, {:invalid_dumped, :nope}} = ETS.put(store, :door, :nope)
      assert {:error, {:invalid_dumped, {0, %{}}}} = ETS.put(store, :door, {0, %{}})
      assert :error == ETS.get(store, :door)
    end
  end
end
