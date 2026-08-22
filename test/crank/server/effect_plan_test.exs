defmodule Crank.Server.EffectPlanTest do
  @moduledoc """
  EffectPlan freeze: `%Crank{}` only, cause `:none | {:delivered, id, event}`,
  CAS proposal with four keys, `ctx.now_ms`, Store.validate/3.
  """

  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.EffectPlan

  defp crank(visit, wants, opts \\ []) do
    %Crank{
      module: Crank.Examples.Door,
      state: Keyword.get(opts, :state, :locked),
      memory: Keyword.get(opts, :memory, %{}),
      visit_seq: visit,
      engine: Keyword.get(opts, :engine, :running),
      wants: wants
    }
  end

  defp snap(visit, opts \\ []) do
    Crank.snapshot(crank(visit, [], opts))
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

  defp assert_proposal(plan) do
    assert Enum.sort(Map.keys(plan)) == [
             :expected_version,
             :machine_id,
             :next_pending,
             :snapshot
           ]

    plan
  end

  defp loaded_base(store, id) do
    assert {:ok, version, snapshot, pending} = Store.load(store, id)
    {id, version, snapshot, pending}
  end

  test "public API is plan_create/4 and plan_turn/4 only" do
    Code.ensure_loaded!(EffectPlan)
    refute function_exported?(EffectPlan, :plan, 2)
    refute function_exported?(EffectPlan, :plan, 3)
    refute function_exported?(EffectPlan, :fold_wants, 1)
    refute function_exported?(EffectPlan, :enqueue, 1)
    refute function_exported?(EffectPlan, :after_commit, 1)
  end

  test "plan_create binds version 0 and Store round-trips next_pending" do
    want = {:send, :mailbox, :unlock}
    plan = EffectPlan.plan_create(:not_found, :door, crank(0, [want]), %{})
    assert_proposal(plan)

    minted = intent(0, want)
    assert plan.machine_id == :door
    assert plan.expected_version == 0
    assert plan.snapshot == snap(0)
    assert plan.next_pending == [minted]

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

    assert {:error, :conflict} ==
             Store.commit(
               store,
               plan.machine_id,
               plan.expected_version,
               plan.snapshot,
               plan.next_pending
             )

    assert {:ok, 1, ^snapshot, [^minted]} = Store.load(store, :door)
  end

  test "plan_create rejects a non-map ctx with the exact map error" do
    assert_raise ArgumentError, ~r/EffectPlan ctx must be a map/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, []), :not_a_map)
    end
  end

  test "plan_turn rejects a non-map ctx with the exact map error" do
    live = intent(0, {:send, :mailbox, :held})
    base = {:door, 1, snap(0), [live]}

    assert_raise ArgumentError, ~r/EffectPlan ctx must be a map/, fn ->
      EffectPlan.plan_turn(base, crank(1, []), :none, :not_a_map)
    end
  end

  test "plan_create rejects a map; extras on %Crank{} are not in the snapshot" do
    assert_raise ArgumentError, ~r/%Crank\{\}/, fn ->
      EffectPlan.plan_create(:not_found, :door, snap(0), %{})
    end

    machine = Map.put(crank(0, [{:after, :shot, 60_000, :fired}]), :noise, :drop_me)
    plan = EffectPlan.plan_create(:not_found, :door, machine, %{now_ms: 10_000})
    refute Map.has_key?(plan.snapshot, :noise)
    assert plan.snapshot == snap(0)
    assert hd(plan.next_pending).due_at == 70_000
    assert hd(plan.next_pending).delivery == :on_transition
  end

  test "plan_create with empty wants commits an empty live list" do
    plan = EffectPlan.plan_create(:not_found, :door, crank(0, []), %{})
    assert_proposal(plan)
    assert plan.next_pending == []
    store = ETS.new()
    snapshot = snap(0)
    assert {:ok, 1} == Store.commit(store, :door, 0, plan.snapshot, plan.next_pending)
    assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
  end

  test "plan_create preserves declaration order, not id order" do
    want_hi = {:send, :z, 1}
    want_lo = {:send, :a, 1}
    plan = EffectPlan.plan_create(:not_found, :door, crank(0, [want_hi, want_lo]), %{})
    assert Enum.map(plan.next_pending, & &1.want) == [want_hi, want_lo]
  end

  test "plan_create rejects visit != 0 or a stopped engine" do
    assert_raise ArgumentError, ~r/visit 0/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(1, []), %{})
    end

    assert_raise ArgumentError, ~r/visit 0/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, [], engine: {:off, :halt}), %{})
    end
  end

  test "plan_turn base must be a loaded row; a map pending fails Store.validate" do
    assert_raise ArgumentError, ~r/Store.load/, fn ->
      EffectPlan.plan_turn(%{}, crank(1, []), :none, %{})
    end

    assert_raise ArgumentError, ~r/Store.validate/, fn ->
      EffectPlan.plan_turn({:door, 1, snap(0), %{}}, crank(0, []), :none, %{})
    end
  end

  test "plan_turn same-visit does not read wants and :none consumes nothing" do
    live = intent(0, {:send, :mailbox, :held})
    base = {:door, 1, snap(0), [live]}
    noisy = crank(0, [{:send, :mailbox, :fresh}, {:next, :go}])
    plan = EffectPlan.plan_turn(base, noisy, :none, %{})
    assert_proposal(plan)
    assert plan.expected_version == 1
    assert plan.next_pending == [live]
  end

  test "plan_turn consumes {:delivered, id, event} for a live timer" do
    timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 70_000)
    send_i = intent(0, {:send, :mailbox, :held})
    base = {:door, 1, snap(0), [timer, send_i]}
    plan = EffectPlan.plan_turn(base, crank(0, []), {:delivered, timer.id, :fired}, %{})
    assert plan.next_pending == [send_i]
  end

  test "plan_turn delivered event must === the stored want event" do
    timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 70_000)
    base = {:door, 1, snap(0), [timer]}

    assert_raise ArgumentError, ~r/live timer\/:next/, fn ->
      EffectPlan.plan_turn(base, crank(0, []), {:delivered, timer.id, :other}, %{})
    end
  end

  test "plan_turn rejects raw wrappers, domain events, and id-only delivered" do
    timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 70_000)
    base = {:door, 1, snap(0), [timer]}
    machine = crank(0, [])

    assert_raise ArgumentError, ~r/:none \| \{:delivered, id, event\}/, fn ->
      EffectPlan.plan_turn(base, machine, {:crank_effect, timer.id, :fired}, %{})
    end

    assert_raise ArgumentError, ~r/:none \| \{:delivered, id, event\}/, fn ->
      EffectPlan.plan_turn(base, machine, :unlock, %{})
    end

    assert_raise ArgumentError, ~r/:none \| \{:delivered, id, event\}/, fn ->
      EffectPlan.plan_turn(base, machine, {:done, timer.id, :ok}, %{})
    end

    assert_raise ArgumentError, ~r/:none \| \{:delivered, id, event\}/, fn ->
      EffectPlan.plan_turn(base, machine, {:delivered, timer.id}, %{})
    end
  end

  test "plan_turn rejects delivered of a live send; :next delivery is allowed" do
    send_i = intent(0, {:send, :mailbox, :held})
    nxt = intent(0, {:next, :go})
    base = {:door, 1, snap(0), [send_i, nxt]}

    assert_raise ArgumentError, ~r/live timer\/:next/, fn ->
      EffectPlan.plan_turn(base, crank(0, []), {:delivered, send_i.id, :held}, %{})
    end

    plan = EffectPlan.plan_turn(base, crank(0, []), {:delivered, nxt.id, :go}, %{})
    assert plan.next_pending == [send_i]
  end

  test "visit-2 identical send does not erase visit-1 ALO; commit is a full list" do
    want = {:send, :mailbox, :ping}
    old = intent(1, want, delivery: :at_least_once)
    store = ETS.new()
    assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [old])
    base = loaded_base(store, :door)

    plan =
      EffectPlan.plan_turn(base, crank(2, [want], state: :unlocked), :none, %{
        delivery: :at_most_once
      })

    assert_proposal(plan)
    new_id = Journal.effect_id(:door, 2, want)
    refute old.id === new_id

    assert Enum.map(plan.next_pending, &{&1.id, &1.delivery}) == [
             {old.id, :at_least_once},
             {new_id, :at_most_once}
           ]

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

  test "off drops timer and :next, keeps immediates, and does not read wants" do
    send_i = intent(1, {:send, :mailbox, :bye})
    timer = intent(1, {:after, 10, :t}, due_at: 1)
    nxt = intent(1, {:next, :go})
    base = {:door, 1, snap(1), [timer, send_i, nxt]}
    off = crank(1, [{:send, :mailbox, :fresh}, {:after, 5, :x}], engine: {:off, :done})
    plan = EffectPlan.plan_turn(base, off, :none, %{})
    assert plan.snapshot.engine == {:off, :done}
    assert plan.next_pending == [send_i]
  end

  test "invalid visit transitions raise; module change raises" do
    base = {:door, 1, snap(1), []}

    assert_raise ArgumentError, ~r/visit frontier/, fn ->
      EffectPlan.plan_turn(base, crank(3, []), :none, %{})
    end

    assert_raise ArgumentError, ~r/visit frontier/, fn ->
      EffectPlan.plan_turn(base, crank(0, []), :none, %{})
    end

    other = %Crank{
      module: Crank.Examples.Turnstile,
      state: :locked,
      memory: %{coins: 0, passes: 0},
      visit_seq: 1,
      engine: :running,
      wants: []
    }

    assert_raise ArgumentError, ~r/module change/, fn ->
      EffectPlan.plan_turn(base, other, :none, %{})
    end

    assert_raise ArgumentError, ~r/state change/, fn ->
      EffectPlan.plan_turn(base, crank(1, [], state: :unlocked), :none, %{})
    end
  end

  test "named timer carries, replaces, and cancels on visit+1" do
    old = intent(0, {:after, :shot, 1_000, :fired}, due_at: 70_000)
    base = {:door, 1, snap(0), [old]}

    carried =
      EffectPlan.plan_turn(base, crank(1, [], state: :unlocked), :none, %{now_ms: 0})

    assert Enum.any?(carried.next_pending, &(&1.id === old.id))

    replacement = {:after, :shot, 500, :other}

    replaced =
      EffectPlan.plan_turn(base, crank(1, [replacement], state: :unlocked), :none, %{now_ms: 0})

    refute Enum.any?(replaced.next_pending, &(&1.id === old.id))
    assert Enum.any?(replaced.next_pending, &(&1.want === replacement))

    cancelled =
      EffectPlan.plan_turn(base, crank(1, [{:cancel, :shot}], state: :unlocked), :none, %{
        now_ms: 0
      })

    refute Enum.any?(cancelled.next_pending, &match?(%{want: {:after, :shot, _, _}}, &1))
  end

  test "timer last-writer fold; duplicate send in one visit raises" do
    first = {:after, :shot, 1_000, :a}
    last = {:after, :shot, 2_000, :b}
    plan = EffectPlan.plan_create(:not_found, :door, crank(0, [first, last]), %{now_ms: 0})
    assert [minted] = plan.next_pending
    assert minted.want === last
    assert minted.due_at == 2_000

    send_w = {:send, :mailbox, :x}

    assert_raise ArgumentError, ~r/duplicate wants/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, [send_w, send_w]), %{})
    end
  end

  test "ctx.now_ms arms timeouts; :now is rejected" do
    want = {:after, 10, :t}
    plan = EffectPlan.plan_create(:not_found, :door, crank(0, [want]), %{now_ms: 100})
    assert hd(plan.next_pending).due_at == 110

    assert_raise ArgumentError, ~r/ctx.now_ms/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, [want]), %{now: 100})
    end

    assert_raise ArgumentError, ~r/ctx.now_ms/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, [want]), %{})
    end
  end

  test "invalid mint does not return a plan a caller could write" do
    store = ETS.new()
    before = Store.load(store, :door)

    assert_raise ArgumentError, ~r/Store.validate/, fn ->
      EffectPlan.plan_create(:not_found, :door, crank(0, [{:send, self(), :x}]), %{})
    end

    assert Store.load(store, :door) == before
  end
end
