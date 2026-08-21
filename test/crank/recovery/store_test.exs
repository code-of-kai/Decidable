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

  defp intent(visit, want) do
    %{
      id: Journal.effect_id(:door, visit, want),
      want: want,
      status: :pending,
      due_at: nil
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

    test "two machine ids do not share versions or intents" do
      store = ETS.new()
      a = snap(0)
      b = snap(0, state: :unlocked)

      assert {:ok, 1} == Store.commit(store, :a, 0, a, %{})
      assert {:ok, 1} == Store.commit(store, :b, 0, b, %{})
      assert {:ok, 1, ^a, []} = Store.load(store, :a)
      assert {:ok, 1, ^b, []} = Store.load(store, :b)
    end
  end
end
