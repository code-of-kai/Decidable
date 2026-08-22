defmodule Crank.Server.Durable.TransactionTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.Durable.Transaction
  alias Crank.Server.EffectPlan

  defp machine do
    Crank.new(Crank.Examples.Door)
  end

  defp persist(pending) do
    store = ETS.new()
    snapshot = Store.snapshot!(Crank.snapshot(machine()))
    assert {:ok, 1} = Store.commit(store, :door, 0, snapshot, pending)
    {store, {:door, 1, snapshot, pending}}
  end

  defp amo(visit, want) do
    %{
      id: Journal.effect_id(:door, visit, want),
      want: want,
      due_at: nil,
      delivery: :at_most_once
    }
  end

  defp alo(visit, want) do
    %{
      id: Journal.effect_id(:door, visit, want),
      want: want,
      due_at: nil,
      delivery: :at_least_once
    }
  end

  test "commit_entry advances the local base and never needs a reload" do
    store = ETS.new()
    m = machine()
    plan = EffectPlan.plan_create(:not_found, :door, m, %{now_ms: 0})
    assert {:ok, {:door, 1, snapshot, pending}} = Transaction.commit_entry(store, plan)
    assert snapshot == plan.snapshot
    assert pending == plan.next_pending
    assert {:ok, 1, ^snapshot, ^pending} = Store.load(store, :door)
  end

  test "commit_entry conflict is terminal shutdown with no retry" do
    store = ETS.new()
    m = machine()
    a = EffectPlan.plan_create(:not_found, :door, m, %{now_ms: 0})
    b = EffectPlan.plan_create(:not_found, :door, m, %{now_ms: 0})
    assert {:ok, _} = Transaction.commit_entry(store, a)

    assert {:shutdown, {:crank_store_conflict, :door, 0}} =
             Transaction.commit_entry(store, b)
  end

  test "AMO drain is claim CAS then dispatch; ALO is dispatch then complete CAS" do
    first = amo(0, {:send, :mailbox, :a})
    second = alo(0, {:send, :other, :b})
    {store, base} = persist([first, second])
    parent = self()

    dispatch = fn intent ->
      {:ok, version, _snapshot, pending} = Store.load(store, :door)
      send(parent, {:dispatch, intent.id, version, Enum.map(pending, & &1.id)})
    end

    assert {:ok, {_id, 3, _snapshot, []}, []} =
             Transaction.drain_immediate(store, base, 0, dispatch)

    assert_receive {:dispatch, id1, 2, live1}
    assert id1 === first.id
    refute first.id in live1

    assert_receive {:dispatch, id2, 2, live2}
    assert id2 === second.id
    assert second.id in live2
  end
end
