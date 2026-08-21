defmodule Crank.SnapshotTest do
  use ExUnit.Case, async: true

  alias Crank.Examples.Door
  alias Crank.Snapshot
  alias Crank.Recovery.Snapshot.ETS

  describe "Plain dump/load round trip" do
    test "dump then load reproduces a machine that satisfies the wants invariant" do
      original =
        Crank.Examples.VendingMachine
        |> Crank.new(price: 75)
        |> Crank.turn({:coin, 25})
        |> Crank.turn({:coin, 50})

      dumped = Snapshot.dump(original)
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

      dumped = Door |> Crank.new() |> Crank.turn(:unlock) |> Snapshot.dump()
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
        {2,
         %{
           module: machine.module,
           state: machine.state,
           memory: Map.put_new(machine.memory, :note, :present),
           visit_seq: machine.visit_seq
         }}
      end

      @impl true
      def load({2, term}) do
        {:ok, Crank.resume(term)}
      end

      def load({1, term}) do
        load({2, migrate(1, term)})
      end

      @impl true
      def migrate(1, term) do
        memory = Map.get(term, :memory, %{})

        term
        |> Map.put(:memory, Map.put_new(memory, :note, :migrated))
        |> Map.put(:visit_seq, 0)
      end
    end

    test "a fixture snapshot at version N-1 loads after a memory field is added" do
      fixture = {1, %{module: Door, state: :locked, memory: %{}}}
      assert {:ok, loaded} = Snapshot.load(fixture, Versioned)
      assert loaded.memory.note == :migrated
      assert loaded.visit_seq == 0
      assert loaded.state == :locked
    end
  end

  describe "ETS store" do
    test "put/get round-trips a dumped snapshot" do
      store = ETS.new()
      machine = Door |> Crank.new() |> Crank.turn(:unlock)
      dumped = Snapshot.dump(machine)

      assert :ok == ETS.put(store, :door_1, dumped)
      assert {:ok, ^dumped} = ETS.get(store, :door_1)
      assert :error == ETS.get(store, :missing)

      assert {:ok, loaded} = Snapshot.load(dumped)
      assert loaded.state == :unlocked
    end
  end
end
