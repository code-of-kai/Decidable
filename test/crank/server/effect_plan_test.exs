defmodule Crank.Server.EffectPlanTest do
  @moduledoc """
  Split EffectPlan API: `plan_create/4` and `plan_turn/4`.

  Plans bind `machine_id` and `expected_version` and carry four-key
  `next_pending`. There is no `plan/2` delta, no `%{enqueue: ...}`, and
  no `after_commit`.
  """

  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.EffectPlan

  defp snap(visit, opts \\ []) do
    %{
      module: Crank.Examples.Door,
      state: Keyword.get(opts, :state, :locked),
      memory: Keyword.get(opts, :memory, %{}),
      visit_seq: visit,
      engine: Keyword.get(opts, :engine, :running)
    }
  end

  defp machine(visit, wants, opts \\ []) do
    snap(visit, opts)
    |> Map.put(:wants, wants)
  end

  defp intent(visit, want, opts \\ []) do
    machine_id = Keyword.get(opts, :machine_id, :door)

    %{
      id: Journal.effect_id(machine_id, visit, want),
      want: want,
      due_at: Keyword.get(opts, :due_at, default_due_at(want)),
      delivery: Keyword.get(opts, :delivery, default_delivery(want))
    }
  end

  defp default_due_at({:after, _, _}), do: 0
  defp default_due_at({:after, _, _, _}), do: 0
  defp default_due_at(_), do: nil

  defp default_delivery({:after, _, _}), do: :on_transition
  defp default_delivery({:after, _, _, _}), do: :on_transition
  defp default_delivery({:next, _}), do: :on_transition
  defp default_delivery(_), do: :at_least_once

  defp refute_delta(plan) do
    refute Map.has_key?(plan, :enqueue)
    refute Map.has_key?(plan, :complete)
    refute Map.has_key?(plan, :cancel)
    refute Map.has_key?(plan, :after_commit)
    refute Map.has_key?(plan, :delta)
    plan
  end

  test "plan/2 is gone; create binds version 0 and commits next_pending" do
    refute function_exported?(EffectPlan, :plan, 2)
    refute function_exported?(EffectPlan, :plan, 3)

    want = {:send, :mailbox, :unlock}
    image = machine(0, [want])
    plan = EffectPlan.plan_create(:not_found, :door, image, %{now: 0})
    refute_delta(plan)

    intent = intent(0, want)
    assert plan.machine_id == :door
    assert plan.expected_version == 0
    assert plan.snapshot == snap(0)
    assert plan.next_pending == [intent]
    assert plan.drain == :barrier

    store = ETS.new()
    snapshot = snap(0)

    assert {:ok, 1} ==
             Store.commit(
               store,
               plan.machine_id,
               plan.expected_version,
               plan.snapshot,
               plan.next_pending
             )

    assert {:ok, 1, ^snapshot, [^intent]} = Store.load(store, :door)
  end

  test "plan_create drops extra machine keys via Crank.snapshot projection" do
    want = {:after, :shot, 60_000, :fired}

    image =
      machine(0, [want], state: :later)
      |> Map.put(:pending, :noise)
      |> Map.put(:noise, :drop_me)

    plan = EffectPlan.plan_create(:not_found, :door, image, %{now: 10_000})
    refute Map.has_key?(plan.snapshot, :pending)
    refute Map.has_key?(plan.snapshot, :noise)
    assert plan.snapshot == snap(0, state: :later)
    assert hd(plan.next_pending).due_at == 70_000
    assert hd(plan.next_pending).delivery == :on_transition
  end

  test "plan_create with empty wants commits an empty live list" do
    plan = EffectPlan.plan_create(:not_found, :door, machine(0, []), %{})
    assert plan.next_pending == []
    store = ETS.new()
    snapshot = snap(0)
    assert {:ok, 1} == Store.commit(store, :door, 0, plan.snapshot, plan.next_pending)
    assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
  end

  test "plan_create preserves declaration order, not id order" do
    want_hi = {:send, :z, 1}
    want_lo = {:send, :a, 1}
    plan = EffectPlan.plan_create(:not_found, :door, machine(0, [want_hi, want_lo]), %{})
    assert Enum.map(plan.next_pending, & &1.want) == [want_hi, want_lo]
  end

  test "plan_turn base must be a loaded row; a map pending raises" do
    assert_raise ArgumentError, ~r/Store.load/, fn ->
      EffectPlan.plan_turn(%{}, machine(1, []), :unlock, %{})
    end

    assert_raise ArgumentError, ~r/declaration order/, fn ->
      EffectPlan.plan_turn({:door, 1, snap(0), %{}}, machine(0, []), :unlock, %{})
    end
  end

  test "plan_turn same-visit does not mint wants and does not consume {:done, id, result}" do
    live = intent(0, {:send, :mailbox, :held})
    base = {:door, 1, snap(0), [live]}
    image = machine(0, [{:send, :mailbox, :fresh}, {:done, live.id, :ok}])
    plan = EffectPlan.plan_turn(base, image, {:done, live.id, :ok}, %{})
    refute_delta(plan)
    assert plan.expected_version == 1
    assert plan.next_pending == [live]
  end

  test "plan_turn consumes only a live {:crank_effect, id, event} timer envelope" do
    timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 70_000)
    send_i = intent(0, {:send, :mailbox, :held})
    base = {:door, 1, snap(0), [timer, send_i]}
    plan = EffectPlan.plan_turn(base, machine(0, []), {:crank_effect, timer.id, :fired}, %{})
    assert plan.next_pending == [send_i]
  end

  test "visit-2 identical send does not erase visit-1 ALO; commit is a full list" do
    want = {:send, :mailbox, :ping}
    old = intent(1, want, delivery: :at_least_once)
    base = {:door, 1, snap(1), [old]}

    plan =
      EffectPlan.plan_turn(base, machine(2, [want], state: :unlocked), :unlock, %{
        delivery: :at_most_once
      })

    new_id = Journal.effect_id(:door, 2, want)
    refute old.id === new_id

    assert Enum.map(plan.next_pending, &{&1.id, &1.delivery}) == [
             {old.id, :at_least_once},
             {new_id, :at_most_once}
           ]

    refute_delta(plan)

    store = ETS.new()
    assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [old])

    assert {:ok, 2} ==
             Store.commit(
               store,
               plan.machine_id,
               plan.expected_version,
               plan.snapshot,
               plan.next_pending
             )

    expected = snap(2, state: :unlocked)
    assert {:ok, 2, ^expected, pending} = Store.load(store, :door)
    assert Enum.map(pending, & &1.id) == [old.id, new_id]
  end

  test "off drops timer and :next and keeps immediates" do
    send_i = intent(1, {:send, :mailbox, :bye})
    timer = intent(1, {:after, 10, :t}, due_at: 1)
    nxt = intent(1, {:next, :go})
    base = {:door, 1, snap(1), [timer, send_i, nxt]}
    off = machine(1, [], engine: {:off, :done})
    plan = EffectPlan.plan_turn(base, off, :stop, %{})
    assert plan.snapshot.engine == {:off, :done}
    assert plan.next_pending == [send_i]
  end

  test "timer last-writer fold; duplicate send in one visit raises" do
    first = {:after, :shot, 1_000, :a}
    last = {:after, :shot, 2_000, :b}
    plan = EffectPlan.plan_create(:not_found, :door, machine(0, [first, last]), %{now: 0})
    assert [intent] = plan.next_pending
    assert intent.want === last
    assert intent.due_at == 2_000

    send_w = {:send, :mailbox, :x}

    assert_raise ArgumentError, ~r/duplicate wants/, fn ->
      EffectPlan.plan_create(:not_found, :door, machine(0, [send_w, send_w]), %{})
    end
  end
end
