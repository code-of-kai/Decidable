defmodule Crank.Recovery.StoreTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS

  defp snap(visit, opts \\ []) do
    %{
      module: Crank.Examples.Door,
      state: Keyword.get(opts, :state, :locked),
      memory: Keyword.get(opts, :memory, %{}),
      visit_seq: visit,
      engine: Keyword.get(opts, :engine, :running)
    }
  end

  defp intent(visit, want, opts \\ []) do
    %{
      id: Keyword.get(opts, :id, Journal.effect_id(:door, visit, want)),
      want: want,
      due_at: Keyword.get(opts, :due_at)
    }
  end

  describe "ETS load/commit" do
    test "first commit at expected 0 creates version 1" do
      store = ETS.new()
      snapshot = snap(0)
      assert :not_found == Store.load(store, :door)

      assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, %{})
      assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
    end

    test "stale expected_version conflicts and does not clobber" do
      store = ETS.new()
      first = snap(0)
      second = snap(1, state: :unlocked)

      assert {:ok, 1} == Store.commit(store, :door, 0, first, %{})
      assert {:error, :conflict} == Store.commit(store, :door, 0, second, %{})
      assert {:ok, 1, ^first, []} = Store.load(store, :door)
    end

    test "enqueue then complete: pending is the live set" do
      store = ETS.new()
      want = {:send, :x, :y}
      pending = intent(1, want)

      assert {:ok, 1} ==
               Store.commit(store, :door, 0, snap(1), %{enqueue: [pending]})

      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)

      assert {:ok, 2} ==
               Store.commit(store, :door, 1, snap(1), %{complete: [pending.id]})

      assert {:ok, 2, _, []} = Store.load(store, :door)
    end

    test "cancel drops a pending intent" do
      store = ETS.new()
      want = {:after, 1_000, :t}
      pending = intent(2, want)

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(2), %{enqueue: [pending]})
      assert {:ok, 2} == Store.commit(store, :door, 1, snap(2), %{cancel: [pending.id]})
      assert {:ok, 2, _, []} = Store.load(store, :door)
    end

    test "enqueue and complete in one delta never leaves the intent pending" do
      store = ETS.new()
      pending = intent(1, {:send, :x, :y})

      assert {:ok, 1} ==
               Store.commit(store, :door, 0, snap(1), %{
                 enqueue: [pending],
                 complete: [pending.id]
               })

      assert {:ok, 1, _, []} = Store.load(store, :door)
    end

    test "snapshot missing visit_seq is rejected before the table is touched" do
      store = ETS.new()
      bad = Map.delete(snap(0), :visit_seq)

      assert_raise ArgumentError, ~r/visit_seq/, fn ->
        Store.commit(store, :door, 0, bad, %{})
      end

      assert :not_found == Store.load(store, :door)
    end

    test "nil store is :no_store, not :not_found" do
      assert {:error, :no_store} == Store.load(nil, :door)

      assert {:error, :no_store} ==
               Store.commit(nil, :door, 0, snap(0), %{})
    end

    test "Crank.snapshot/1 is a valid Store snapshot" do
      store = ETS.new()
      machine = Crank.Examples.Door |> Crank.new() |> Crank.turn(:unlock)
      snapshot = Crank.snapshot(machine)
      refute Map.has_key?(snapshot, :pending)

      assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, %{})
      assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
    end

    test "commit drops extra keys including pending from the stored snapshot" do
      store = ETS.new()
      dirty = Map.put(snap(0), :pending, %{})
      assert {:ok, 1} == Store.commit(store, :door, 0, dirty, %{})
      assert {:ok, 1, stored, []} = Store.load(store, :door)
      refute Map.has_key?(stored, :pending)
      assert stored == snap(0)
    end

    test "concurrent first commits: exactly one winner, rest conflict" do
      store = ETS.new()
      n = 128

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            Store.commit(store, :door, 0, snap(0, memory: %{who: i}), %{})
          end,
          max_concurrency: n,
          timeout: 5_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:ok, 1})) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == n - 1
      assert {:ok, 1, winner, []} = Store.load(store, :door)
      assert winner.memory.who in 1..n
    end

    test "concurrent updates at the same expected version: exactly one winner" do
      store = ETS.new()
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(0), %{})
      n = 64

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            Store.commit(store, :door, 1, snap(1, memory: %{who: i}), %{})
          end,
          max_concurrency: n,
          timeout: 5_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:ok, 2})) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == n - 1
      assert {:ok, 2, winner, []} = Store.load(store, :door)
      assert winner.memory.who in 1..n
      assert winner.visit_seq == 1
    end

    test "two machine ids do not share versions or intents" do
      store = ETS.new()
      a = snap(0)
      b = snap(0, state: :unlocked)

      assert {:ok, 1} == Store.commit(store, :a, 0, a, %{})
      assert {:ok, 1} == Store.commit(store, :b, 0, b, %{})
      assert {:ok, 1, ^a, []} = Store.load(store, :a)
      assert {:ok, 1, ^b, []} = Store.load(store, :b)
    end

    test "complete uses === so id 1 does not drop 1.0" do
      store = ETS.new()
      one = %{id: 1, want: {:send, :x, :y}, due_at: nil}
      one_dot = %{id: 1.0, want: {:send, :z, :y}, due_at: nil}

      assert {:ok, 1} ==
               Store.commit(store, :door, 0, snap(0), %{enqueue: [one, one_dot]})

      assert {:ok, 2} == Store.commit(store, :door, 1, snap(0), %{complete: [1]})
      assert {:ok, 2, _, [^one_dot]} = Store.load(store, :door)
    end

    test "machine ids 1 and 1.0 are isolated on one table" do
      store = ETS.new()
      a = snap(0, memory: %{k: :a})
      b = snap(0, memory: %{k: :b})

      assert {:ok, 1} == Store.commit(store, 1, 0, a, %{})
      assert {:ok, 1} == Store.commit(store, 1.0, 0, b, %{})
      assert {:ok, 1, ^a, []} = Store.load(store, 1)
      assert {:ok, 1, ^b, []} = Store.load(store, 1.0)
    end

    test "enqueue preserves declaration order, not id order" do
      store = ETS.new()
      first = intent(1, {:send, :a, 1}, id: {:z, 2})
      second = intent(1, {:send, :b, 1}, id: {:a, 1})

      assert {:ok, 1} ==
               Store.commit(store, :door, 0, snap(1), %{enqueue: [first, second]})

      assert {:ok, 1, _, [^first, ^second]} = Store.load(store, :door)
    end

    test "re-enqueue of a live id fails and does not touch the row" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), %{enqueue: [live]})

      assert {:error, {:invalid_delta, {:duplicate, live.id}}} ==
               Store.commit(store, :door, 1, snap(2), %{enqueue: [live]})

      assert {:ok, 1, stored, [^live]} = Store.load(store, :door)
      assert stored == snap(1)
    end

    test "unknown complete fails and does not touch the row" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), %{enqueue: [live]})

      assert {:error, {:invalid_delta, {:unknown, :nope}}} ==
               Store.commit(store, :door, 1, snap(1), %{complete: [:nope]})

      assert {:ok, 1, _, [^live]} = Store.load(store, :door)
    end

    test "unknown cancel fails and does not touch the row" do
      store = ETS.new()
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(0), %{})

      assert {:error, {:invalid_delta, {:unknown, :nope}}} ==
               Store.commit(store, :door, 1, snap(0), %{cancel: [:nope]})

      assert {:ok, 1, _, []} = Store.load(store, :door)
    end

    test "complete and cancel of the same id conflict without writing" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), %{enqueue: [live]})

      assert {:error, {:invalid_delta, {:conflict, live.id}}} ==
               Store.commit(store, :door, 1, snap(1), %{
                 complete: [live.id],
                 cancel: [live.id]
               })

      assert {:ok, 1, _, [^live]} = Store.load(store, :door)
    end

    test "malformed enqueue fails before the first insert" do
      store = ETS.new()

      assert {:error, {:invalid_delta, {:malformed, :nope}}} ==
               Store.commit(store, :door, 0, snap(0), %{enqueue: [:nope]})

      assert :not_found == Store.load(store, :door)
    end

    test "status on an intent is malformed, not stored as a live flag" do
      store = ETS.new()
      bad = Map.put(intent(1, {:send, :x, :y}), :status, :pending)

      assert {:error, {:invalid_delta, {:malformed, ^bad}}} =
               Store.commit(store, :door, 0, snap(1), %{enqueue: [bad]})

      assert :not_found == Store.load(store, :door)
    end

    test "CAS update works when the machine id is :_ or :\"$1\"" do
      Enum.each([:_, :"$1"], fn id ->
        store = ETS.new()
        first = snap(0)
        second = snap(1, state: :unlocked)

        assert {:ok, 1} == Store.commit(store, id, 0, first, %{})
        assert {:ok, 2} == Store.commit(store, id, 1, second, %{})
        assert {:error, :conflict} == Store.commit(store, id, 1, first, %{})
        assert {:ok, 2, ^second, []} = Store.load(store, id)
      end)
    end
  end

  describe "apply_delta/2" do
    test "enqueue then complete of the same id in one delta leaves nothing live" do
      pending = intent(1, {:send, :x, :y})

      assert {:ok, []} ==
               Store.apply_delta([], %{enqueue: [pending], complete: [pending.id]})
    end

    test "duplicate id inside one enqueue list fails" do
      a = intent(1, {:send, :x, :y}, id: :same)
      b = intent(1, {:send, :z, :y}, id: :same)
      assert {:error, {:duplicate, :same}} == Store.apply_delta([], %{enqueue: [a, b]})
    end
  end
end
