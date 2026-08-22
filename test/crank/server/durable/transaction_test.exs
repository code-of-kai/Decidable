defmodule Crank.Server.Durable.TransactionTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.Durable.Transaction
  alias Crank.Server.EffectPlan

  defmodule Fake do
    @moduledoc false
    defstruct [:reply, :from]

    def commit(%{from: from, reply: reply}, _id, _expected, _snapshot, _pending) do
      send(from, :backend_commit)
      invoke(reply)
    end

    def load(%{from: from, reply: reply}, _id) do
      send(from, :backend_load)
      invoke(reply)
    end

    defp invoke(fun) when is_function(fun, 0), do: fun.()
    defp invoke(reply), do: reply
  end

  defp machine do
    Crank.new(Crank.Examples.Door)
  end

  defp snapshot do
    Store.snapshot!(Crank.snapshot(machine()))
  end

  defp persist(pending) do
    store = ETS.new()
    snap = snapshot()
    assert {:ok, 1} = Store.commit(store, :door, 0, snap, pending)
    {store, {:door, 1, snap, pending}}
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

  defp fake(reply) do
    %Fake{reply: reply, from: self()}
  end

  defp refute_load do
    refute_received :backend_load
  end

  test "commit_entry advances the local base and never needs a reload" do
    store = ETS.new()
    m = machine()
    plan = EffectPlan.plan_create(:not_found, :door, m, %{now_ms: 0})
    assert {:ok, {:door, 1, snap, pending}} = Transaction.commit_entry(store, plan)
    assert snap == plan.snapshot
    assert pending == plan.next_pending
    assert {:ok, 1, ^snap, ^pending} = Store.load(store, :door)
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

  test "AMO drain is claim CAS then dispatch; ALO is plan then dispatch then complete CAS" do
    first = amo(0, {:send, :mailbox, :a})
    second = alo(0, {:send, :other, :b})
    {store, base} = persist([first, second])
    parent = self()

    dispatch = fn intent ->
      {:ok, version, _snap, pending} = Store.load(store, :door)
      send(parent, {:dispatch, intent.id, version, Enum.map(pending, & &1.id)})
    end

    assert {:ok, {_id, 3, _snap, []}} = Transaction.drain_immediate(store, base, dispatch)

    assert_receive {:dispatch, id1, 2, live1}
    assert id1 === first.id
    refute first.id in live1

    assert_receive {:dispatch, id2, 2, live2}
    assert id2 === second.id
    assert second.id in live2
  end

  test "bogus success is a non-shutdown store error, never a trusted base, and never loads" do
    plan = EffectPlan.plan_create(:not_found, :door, machine(), %{now_ms: 0})
    store = fake({:ok, 99})

    assert {:error, {:crank_store_error, :door, {:unexpected_version, 99}}} =
             Transaction.commit_entry(store, plan)

    assert_received :backend_commit
    refute_load()

    store = fake({:ok, 1.0})

    assert {:error, {:crank_store_error, :door, {:unexpected_version, 1.0}}} =
             Transaction.commit_entry(store, plan)

    refute_load()
  end

  test "generic backend error and non-tuple result are non-shutdown store errors" do
    plan = EffectPlan.plan_create(:not_found, :door, machine(), %{now_ms: 0})

    assert {:error, {:crank_store_error, :door, :disk}} =
             Transaction.commit_entry(fake({:error, :disk}), plan)

    assert {:error, {:crank_store_error, :door, {:unexpected_result, :bogus}}} =
             Transaction.commit_entry(fake(:bogus), plan)

    refute_load()
  end

  test "exact expected+1 from a fake backend is local success with no load" do
    plan = EffectPlan.plan_create(:not_found, :door, machine(), %{now_ms: 0})
    store = fake({:ok, 1})
    assert {:ok, {:door, 1, snap, pending}} = Transaction.commit_entry(store, plan)
    assert snap == plan.snapshot
    assert pending == plan.next_pending
    assert_received :backend_commit
    refute_load()
  end

  test "AMO conflict and bogus claim success never dispatch" do
    first = amo(0, {:send, :mailbox, :a})
    parent = self()
    dispatch = fn intent -> send(parent, {:dispatch, intent.id}) end

    {store, base} = persist([first])
    {_id, 1, snap, _pending} = base
    assert {:ok, 2} = Store.commit(store, :door, 1, snap, [])

    assert {:shutdown, {:crank_store_conflict, :door, 1}} =
             Transaction.drain_immediate(store, base, dispatch)

    refute_received {:dispatch, _}

    fake_store = fake({:ok, 99})
    live = {:door, 1, snapshot(), [first]}

    assert {:error, {:crank_store_error, :door, {:unexpected_version, 99}}} =
             Transaction.drain_immediate(fake_store, live, dispatch)

    refute_received {:dispatch, _}
    refute_load()
  end

  test "ALO conflict dispatches exactly once and has no tail" do
    first = alo(0, {:send, :mailbox, :a})
    second = amo(0, {:send, :other, :b})
    {store, base} = persist([first, second])
    {_id, 1, snap, pending} = base
    assert {:ok, 2} = Store.commit(store, :door, 1, snap, pending)

    parent = self()
    dispatch = fn intent -> send(parent, {:dispatch, intent.id}) end

    assert {:shutdown, {:crank_store_conflict, :door, 1}} =
             Transaction.drain_immediate(store, base, dispatch)

    assert_received {:dispatch, id}
    assert id === first.id
    refute_received {:dispatch, _}
  end

  test "Store callback exit(:shutdown) is a non-shutdown failure and AMO does not dispatch" do
    first = amo(0, {:send, :mailbox, :a})
    live = {:door, 1, snapshot(), [first]}
    store = fake(fn -> exit(:shutdown) end)
    parent = self()
    dispatch = fn intent -> send(parent, {:dispatch, intent.id}) end

    assert {:error, {:crank_store_callback_failure, :commit, :door, :exit, :shutdown}} =
             Transaction.drain_immediate(store, live, dispatch)

    refute_received {:dispatch, _}
    refute_load()
  end

  test "load_entry wraps callback exit({:shutdown, reason}) as non-shutdown failure" do
    store = fake(fn -> exit({:shutdown, :gone}) end)

    assert {:error, {:crank_store_callback_failure, :load, :door, :exit, {:shutdown, :gone}}} =
             Transaction.load_entry(store, :door)

    assert_received :backend_load
  end

  test "load_entry maps returned shutdown and malformed results to non-shutdown store errors" do
    assert {:error, {:crank_store_error, :door, :shutdown}} =
             Transaction.load_entry(fake({:error, :shutdown}), :door)

    assert {:error, {:crank_store_error, :door, {:shutdown, :gone}}} =
             Transaction.load_entry(fake({:error, {:shutdown, :gone}}), :door)

    assert {:error, {:crank_store_error, :door, {:unexpected_result, :bogus}}} =
             Transaction.load_entry(fake(:bogus), :door)
  end

  test "ALO dispatch raise/throw/exit leaves the pre-dispatch version with the live intent" do
    Enum.each(
      [
        {:error, %RuntimeError{message: "alo boom"}, fn -> raise "alo boom" end},
        {:throw, :alo_nope, fn -> throw(:alo_nope) end},
        {:exit, :alo_nope, fn -> exit(:alo_nope) end}
      ],
      fn {kind, reason, boom} ->
        first = alo(0, {:send, :mailbox, :a})
        {store, base} = persist([first])

        assert {^kind, ^reason} =
                 crash_dispatch(store, base, fn _ -> boom.() end)

        assert {:ok, 1, _snap, [^first]} = Store.load(store, :door)
      end
    )
  end

  test "AMO dispatch raise/throw/exit keeps the claim committed and the intent absent" do
    Enum.each(
      [
        {:error, %RuntimeError{message: "amo boom"}, fn -> raise "amo boom" end},
        {:throw, :amo_nope, fn -> throw(:amo_nope) end},
        {:exit, :amo_nope, fn -> exit(:amo_nope) end}
      ],
      fn {kind, reason, boom} ->
        first = amo(0, {:send, :mailbox, :a})
        {store, base} = persist([first])

        assert {^kind, ^reason} =
                 crash_dispatch(store, base, fn _ -> boom.() end)

        assert {:ok, 2, _snap, []} = Store.load(store, :door)
      end
    )
  end

  defp crash_dispatch(store, base, dispatch) do
    Transaction.drain_immediate(store, base, dispatch)
    flunk("expected dispatch to crash")
  rescue
    e -> {:error, e}
  catch
    kind, reason when kind in [:throw, :exit] -> {kind, reason}
  end
end
