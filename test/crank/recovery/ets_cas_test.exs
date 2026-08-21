defmodule Crank.Recovery.EtsCasTest do
  @moduledoc """
  ETS compare-and-set: second commit, identity, order, concurrency.

  `Store.commit/5` takes the complete ordered live pending list, not a
  delta. Match-spec-like machine ids compare as data. `1` and `1.0` are
  distinct keys. Creation is `insert_new/2`; updates are `select_replace/2`.
  Intent ids are minted with `Journal.effect_id(machine_id, visit, want)`.
  """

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

  defp intent(machine_id, visit, want, opts \\ []) do
    due_at =
      Keyword.get_lazy(opts, :due_at, fn ->
        case want do
          {:after, _, _} -> 0
          {:after, _, _, _} -> 0
          _ -> nil
        end
      end)

    delivery =
      Keyword.get_lazy(opts, :delivery, fn ->
        case want do
          {:after, _, _} -> :on_transition
          {:after, _, _, _} -> :on_transition
          {:next, _} -> :on_transition
          _ -> :at_least_once
        end
      end)

    %{
      id: Journal.effect_id(machine_id, visit, want),
      want: want,
      due_at: due_at,
      delivery: delivery
    }
  end

  describe "CAS second commit with match-spec-like machine ids" do
    test "version 1 to 2 when the id is :_" do
      assert_second_commit(:_)
    end

    test "version 1 to 2 when the id is :\"$1\"" do
      assert_second_commit(:"$1")
    end

    test "version 1 to 2 when the id is a nested match-spec-like tuple" do
      assert_second_commit({:"$1", :_})
    end

    test "version 1 to 2 when the id is a nested match-spec-like list" do
      assert_second_commit([:"$2"])
    end

    test "CAS of a match-spec-like id does not match or clobber sibling rows" do
      store = ETS.new()
      door = snap(0, memory: %{k: :door})
      wild = snap(0, memory: %{k: :wild})
      dollar = snap(0, memory: %{k: :dollar})
      nested = snap(0, memory: %{k: :nested})
      listed = snap(0, memory: %{k: :listed})

      assert {:ok, 1} == Store.commit(store, :door, 0, door, [])
      assert {:ok, 1} == Store.commit(store, :_, 0, wild, [])
      assert {:ok, 1} == Store.commit(store, :"$1", 0, dollar, [])
      assert {:ok, 1} == Store.commit(store, {:"$1", :_}, 0, nested, [])
      assert {:ok, 1} == Store.commit(store, [:"$2"], 0, listed, [])

      wild2 = snap(1, memory: %{k: :wild2}, state: :unlocked)
      live = [intent(:_, 1, {:send, :x, :y})]

      assert {:ok, 2} == Store.commit(store, :_, 1, wild2, live)
      assert {:ok, 2, ^wild2, ^live} = Store.load(store, :_)
      assert {:ok, 1, ^door, []} = Store.load(store, :door)
      assert {:ok, 1, ^dollar, []} = Store.load(store, :"$1")
      assert {:ok, 1, ^nested, []} = Store.load(store, {:"$1", :_})
      assert {:ok, 1, ^listed, []} = Store.load(store, [:"$2"])

      dollar2 = snap(1, memory: %{k: :dollar2})
      assert {:ok, 2} == Store.commit(store, :"$1", 1, dollar2, [])
      assert {:ok, 2, ^dollar2, []} = Store.load(store, :"$1")
      assert {:ok, 2, ^wild2, ^live} = Store.load(store, :_)
      assert {:ok, 1, ^door, []} = Store.load(store, :door)
      assert {:ok, 1, ^nested, []} = Store.load(store, {:"$1", :_})
      assert {:ok, 1, ^listed, []} = Store.load(store, [:"$2"])
    end
  end

  describe "numeric machine ids on one table" do
    test "machine ids 1 and 1.0 are isolated on one table" do
      store = ETS.new()
      a = snap(0, memory: %{k: :int})
      b = snap(0, memory: %{k: :float})
      pending_a = [intent(1, 0, {:send, :a, 1})]
      pending_b = [intent(1.0, 0, {:after, 1_000, :t}, due_at: 5_000)]

      assert {:ok, 1} == Store.commit(store, 1, 0, a, pending_a)
      assert {:ok, 1} == Store.commit(store, 1.0, 0, b, pending_b)
      assert {:ok, 1, ^a, ^pending_a} = Store.load(store, 1)
      assert {:ok, 1, ^b, ^pending_b} = Store.load(store, 1.0)

      a2 = snap(1, memory: %{k: :int2})
      assert {:ok, 2} == Store.commit(store, 1, 1, a2, pending_a)
      assert {:ok, 2, ^a2, ^pending_a} = Store.load(store, 1)
      assert {:ok, 1, ^b, ^pending_b} = Store.load(store, 1.0)

      b2 = snap(1, memory: %{k: :float2}, state: :unlocked)
      assert {:ok, 2} == Store.commit(store, 1.0, 1, b2, pending_b)
      assert {:ok, 2, ^a2, ^pending_a} = Store.load(store, 1)
      assert {:ok, 2, ^b2, ^pending_b} = Store.load(store, 1.0)
    end
  end

  describe "pending list order" do
    test "pending list order round-trips through create and CAS update" do
      store = ETS.new()
      first = intent(:door, 1, {:send, :a, 1})
      second = intent(:door, 1, {:after, 1_000, :t}, due_at: 10)
      third = intent(:door, 2, {:send, :c, 1})

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [first, second])
      assert {:ok, 1, _, [^first, ^second]} = Store.load(store, :door)

      assert {:ok, 2} == Store.commit(store, :door, 1, snap(2), [third, first, second])
      assert {:ok, 2, _, [^third, ^first, ^second]} = Store.load(store, :door)
    end
  end

  describe "CAS concurrency" do
    test "concurrent first commits: exactly one winner, rest conflict" do
      store = ETS.new()
      n = 128

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            Store.commit(store, :door, 0, snap(0, memory: %{who: i}), [])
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
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(0), [])
      n = 64

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            Store.commit(store, :door, 1, snap(1, memory: %{who: i}), [])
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
  end

  defp assert_second_commit(id) do
    store = ETS.new()
    first = snap(0)
    second = snap(1, state: :unlocked)
    pending = [intent(id, 1, {:send, :x, :y})]

    assert {:ok, 1} == Store.commit(store, id, 0, first, [])
    assert {:ok, 1, ^first, []} = Store.load(store, id)

    assert {:ok, 2} == Store.commit(store, id, 1, second, pending)
    assert {:ok, 2, ^second, ^pending} = Store.load(store, id)

    assert {:error, :conflict} == Store.commit(store, id, 1, first, [])
    assert {:ok, 2, ^second, ^pending} = Store.load(store, id)
  end
end
