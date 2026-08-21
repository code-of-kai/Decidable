defmodule Crank.Server.EffectProtocolTest do
  @moduledoc """
  Store-backed EffectProtocol: the first positive base is `Store.commit/5`
  then `Store.load/2`. After a successful CAS the trusted next base is
  `{returned_version, proposal.snapshot, proposal.next_pending}`, not a
  reload. Recovery immediate steps carry the full stored intent.
  This module does not dispatch; AMO/ALO IO order is a Server proof.
  """

  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.EffectProtocol

  defmodule BoomClock do
    @moduledoc false
    def unix_ms(_), do: raise("recovery_actions takes now_ms, not Clock")
    def monotonic(_), do: raise("recovery_actions takes now_ms, not Clock")
  end

  defp snap(visit, opts \\ []) do
    snapshot =
      Crank.snapshot(%Crank{
        module: Crank.Examples.Door,
        state: Keyword.get(opts, :state, :locked),
        memory: Keyword.get(opts, :memory, %{}),
        visit_seq: visit,
        engine: Keyword.get(opts, :engine, :running)
      })

    assert is_atom(snapshot.module)
    assert map_size(snapshot) == 5
    refute is_struct(snapshot)
    snapshot
  end

  defp intent(visit, want, opts \\ []) do
    machine_id = Keyword.get(opts, :machine_id, :door)

    due_at =
      Keyword.get_lazy(opts, :due_at, fn ->
        case want do
          {:after, ms, _} when is_integer(ms) -> Keyword.get(opts, :deadline, 0)
          {:after, _name, ms, _} when is_integer(ms) -> Keyword.get(opts, :deadline, 0)
          _ -> nil
        end
      end)

    %{
      id: Journal.effect_id(machine_id, visit, want),
      want: want,
      due_at: due_at,
      delivery: Keyword.get(opts, :delivery, default_delivery(want))
    }
  end

  defp default_delivery({:after, _, _}), do: :on_transition
  defp default_delivery({:after, _, _, _}), do: :on_transition
  defp default_delivery({:next, _}), do: :on_transition
  defp default_delivery(_), do: :at_least_once

  defp amo(visit, want, opts \\ []) do
    intent(visit, want, Keyword.put(opts, :delivery, :at_most_once))
  end

  defp alo(visit, want, opts \\ []) do
    intent(visit, want, Keyword.put(opts, :delivery, :at_least_once))
  end

  defp persist(pending, opts \\ []) do
    store = ETS.new()
    machine_id = Keyword.get(opts, :machine_id, :door)
    snapshot = snap(Keyword.get(opts, :visit, 0), opts)
    assert {:ok, version} = Store.commit(store, machine_id, 0, snapshot, pending)
    assert {:ok, ^version, ^snapshot, loaded} = Store.load(store, machine_id)
    {store, {machine_id, version, snapshot, loaded}}
  end

  defp reload(store, machine_id) do
    assert {:ok, version, snapshot, pending} = Store.load(store, machine_id)
    {machine_id, version, snapshot, pending}
  end

  defp apply_plan!(store, plan) do
    assert {:ok, next} =
             Store.commit(
               store,
               plan.machine_id,
               plan.expected_version,
               plan.snapshot,
               plan.next_pending
             )

    assert next === plan.expected_version + 1
    assert {:ok, ^next, snapshot, pending} = Store.load(store, plan.machine_id)
    assert snapshot == plan.snapshot
    assert pending == plan.next_pending
    {plan.machine_id, next, plan.snapshot, plan.next_pending}
  end

  defp plant(%ETS{table: table}, id, version, snapshot, pending) do
    true = :ets.insert(table, {id, version, snapshot, pending})
    :ok
  end

  defp planted_row(store, id) do
    %ETS{table: table} = store
    [{^id, version, snapshot, pending}] = :ets.lookup(table, id)
    {id, version, snapshot, pending}
  end

  defp refute_flat_after_commit(plan) when is_map(plan) do
    refute Map.has_key?(plan, :after_commit)
    refute Map.has_key?(plan, :immediate_drain)
    refute Map.has_key?(plan, :deferred)
    plan
  end

  defp assert_cas(plan, {machine_id, version, snapshot, _pending}) do
    refute_flat_after_commit(plan)
    assert plan.machine_id === machine_id
    assert plan.expected_version === version
    assert plan.snapshot == snapshot
    plan
  end

  defp assert_immediate_step(actions, step) do
    refute_flat_after_commit(actions)
    assert Enum.sort(Map.keys(actions)) == [:step]
    assert actions.step === step
    actions
  end

  describe "surface" do
    test "no drain/2 and no recovery_actions/3" do
      Code.ensure_loaded!(EffectProtocol)
      refute function_exported?(EffectProtocol, :drain, 1)
      refute function_exported?(EffectProtocol, :drain, 2)
      refute function_exported?(EffectProtocol, :recovery_actions, 3)
      assert function_exported?(EffectProtocol, :plan_claim_amo, 2)
      assert function_exported?(EffectProtocol, :plan_complete_alo, 2)
      assert function_exported?(EffectProtocol, :recovery_actions, 2)
    end

    test "bare pending list and non-positive version are not a base" do
      first = amo(0, {:send, :mailbox, :y})

      assert_raise ArgumentError, ~r/version > 0/, fn ->
        EffectProtocol.plan_claim_amo([first], first.id)
      end

      assert_raise ArgumentError, ~r/version > 0/, fn ->
        EffectProtocol.plan_complete_alo([alo(0, {:send, :mailbox, :y})], :id)
      end

      assert_raise ArgumentError, ~r/version > 0/, fn ->
        EffectProtocol.recovery_actions([first], 0)
      end

      zero = {:door, 0, snap(0), [first]}

      assert_raise ArgumentError, ~r/version > 0/, fn ->
        EffectProtocol.plan_claim_amo(zero, first.id)
      end

      assert_raise ArgumentError, ~r/version > 0/, fn ->
        EffectProtocol.recovery_actions({:door, 0, snap(0), []}, 0)
      end
    end
  end

  describe "plan_claim_amo/2" do
    test "removes exactly one earliest AMO immediate, skipping timer and :next" do
      timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 1_000)
      nxt = intent(0, {:next, :go})
      first = amo(0, {:send, :mailbox, :y})
      telem = amo(0, {:telemetry, [:door, :locked], %{count: 1}, %{}})
      later = amo(0, {:send, :other, :y})
      pending = [timer, first, nxt, telem, later]
      {store, row} = persist(pending)

      plan = EffectProtocol.plan_claim_amo(row, first.id)
      assert_cas(plan, row)

      assert Enum.sort(Map.keys(plan)) == [
               :execute,
               :expected_version,
               :machine_id,
               :next_pending,
               :snapshot
             ]

      assert plan.execute === first
      assert plan.execute.delivery === :at_most_once
      assert plan.next_pending == [timer, nxt, telem, later]

      loaded = apply_plan!(store, plan)
      {_id, 2, _snapshot, pending2} = loaded
      assert pending2 == [timer, nxt, telem, later]
      refute Enum.any?(pending2, &(&1.id === first.id))
    end

    test "wrong id raises; store is unchanged" do
      timer = intent(0, {:after, 1_000, :t}, due_at: 1_000)
      nxt = intent(0, {:next, :go})
      first = amo(0, {:send, :mailbox, :y})
      later = amo(0, {:send, :other, :y})
      alo_send = alo(0, {:send, :mailbox, :b})
      {store, row} = persist([timer, first, nxt, later])
      before = Store.load(store, :door)

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row, later.id)
      end

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row, timer.id)
      end

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row, nxt.id)
      end

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row, :not_live)
      end

      assert Store.load(store, :door) == before

      {_store2, alo_row} = persist([alo_send, first])

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(alo_row, first.id)
      end
    end

    test "claim plan carries execute; this module does not dispatch" do
      first = amo(0, {:send, :mailbox, :held})
      {_store, row} = persist([first])
      plan = EffectProtocol.plan_claim_amo(row, first.id)
      assert_cas(plan, row)
      assert plan.execute === first
      refute Map.has_key?(plan, :dispatch)
    end

    test "AMO recovery step is id-only; no want or intent payload" do
      first = amo(0, {:send, :mailbox, :held})
      {_store, row} = persist([first])
      actions = EffectProtocol.recovery_actions(row, 0)
      assert_immediate_step(actions, {:claim_amo, first.id})
      assert actions.step === {:claim_amo, first.id}
      refute match?({:claim_amo, %{want: _}}, actions.step)
      refute match?({:claim_amo, %{id: _, want: _, due_at: _, delivery: _}}, actions.step)
      plan = EffectProtocol.plan_claim_amo(row, first.id)
      assert plan.execute === first
    end

    test "two writers at the same version: one CAS wins, loser conflicts" do
      first = amo(0, {:send, :mailbox, :y})
      {store, row} = persist([first])
      a = EffectProtocol.plan_claim_amo(row, first.id)
      b = EffectProtocol.plan_claim_amo(row, first.id)
      assert a.expected_version === b.expected_version

      assert {:ok, 2} ==
               Store.commit(store, a.machine_id, a.expected_version, a.snapshot, a.next_pending)

      assert {:error, :conflict} ==
               Store.commit(store, b.machine_id, b.expected_version, b.snapshot, b.next_pending)

      {_id, 2, _snapshot, pending} = reload(store, :door)
      assert pending == []
    end

    test "after successful CAS the next base is local, not a reload" do
      first = amo(0, {:send, :mailbox, :y})
      later = amo(0, {:send, :other, :z})
      {store, row} = persist([first, later])
      plan = EffectProtocol.plan_claim_amo(row, first.id)

      assert {:ok, 2} ==
               Store.commit(
                 store,
                 plan.machine_id,
                 plan.expected_version,
                 plan.snapshot,
                 plan.next_pending
               )

      local = {plan.machine_id, 2, plan.snapshot, plan.next_pending}
      assert {:ok, 3} == Store.commit(store, plan.machine_id, 2, plan.snapshot, [])
      reloaded = reload(store, :door)
      {_id, 3, _snapshot, []} = reloaded
      assert_immediate_step(EffectProtocol.recovery_actions(local, 0), {:claim_amo, later.id})
      assert EffectProtocol.recovery_actions(reloaded, 0) == %{step: :deferred, actions: []}
    end
  end

  describe "plan_complete_alo/2" do
    test "removes exactly one earliest ALO immediate; commit increments version" do
      timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 1_000)
      nxt = intent(0, {:next, :go})
      first = alo(0, {:send, :mailbox, :y})
      telem = alo(0, {:telemetry, [:door, :locked], %{count: 1}, %{}})
      later = alo(0, {:send, :other, :y})
      {store, row} = persist([timer, first, nxt, telem, later])

      plan = EffectProtocol.plan_complete_alo(row, first.id)
      assert_cas(plan, row)

      assert Enum.sort(Map.keys(plan)) == [
               :expected_version,
               :machine_id,
               :next_pending,
               :snapshot
             ]

      refute Map.has_key?(plan, :execute)
      loaded = apply_plan!(store, plan)
      {_id, 2, _snapshot, pending} = loaded
      assert pending == [timer, nxt, telem, later]
    end

    test "wrong id raises" do
      timer = intent(0, {:after, 1_000, :t}, due_at: 1_000)
      nxt = intent(0, {:next, :go})
      first = alo(0, {:send, :mailbox, :y})
      later = alo(0, {:send, :other, :y})
      amo_send = amo(0, {:send, :mailbox, :b})
      {_store, row} = persist([timer, first, nxt, later])

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_complete_alo(row, later.id)
      end

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_complete_alo(row, timer.id)
      end

      {_store2, mixed} = persist([amo_send, first])

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_complete_alo(mixed, first.id)
      end
    end
  end

  describe "recovery_actions/2" do
    test "never mints from wants; immediate step is the stored intent" do
      live = alo(1, {:send, :mailbox, :y})
      timer = intent(1, {:after, :shot, 1_000, :fired}, due_at: 4_000)
      nxt = intent(1, {:next, :go})
      {_store, row} = persist([live, timer, nxt], visit: 1)
      {_id, _version, snapshot, _pending} = row
      refute Map.has_key?(snapshot, :wants)

      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert_immediate_step(actions, {:dispatch_alo, live})
      minted_id = Journal.effect_id(:door, 1, {:send, :fresh, :mint})
      refute match?({:dispatch_alo, %{id: ^minted_id}}, actions.step)
    end

    test "now_ms is an argument; Clock is not consulted" do
      timer = intent(0, {:after, 1_000, :t}, due_at: 5_000)
      nxt = intent(0, {:next, :go})
      {_store, row} = persist([timer, nxt])

      assert_raise ArgumentError, ~r/now_ms must be an integer/, fn ->
        EffectProtocol.recovery_actions(row, {BoomClock, nil})
      end

      actions = EffectProtocol.recovery_actions(row, 4_000)
      assert Enum.sort(Map.keys(actions)) == [:actions, :step]
      assert actions.step == :deferred
      assert actions.actions == [{:queue_next, nxt}]
      refute Enum.any?(actions.actions, &match?({:arm_timer, ^timer, _}, &1))
    end

    test "off immediates drain one CAS step at a time; leftover deferred is rejected" do
      amo_send = amo(0, {:send, :mailbox, :y})
      alo_send = alo(0, {:send, :other, :b})
      telem = alo(0, {:telemetry, [:door, :off], %{count: 1}, %{}})
      {store, row} = persist([amo_send, alo_send, telem], engine: {:off, :planned})

      assert_immediate_step(
        EffectProtocol.recovery_actions(row, 1_000),
        {:claim_amo, amo_send.id}
      )

      after_amo = apply_plan!(store, EffectProtocol.plan_claim_amo(row, amo_send.id))

      assert_immediate_step(
        EffectProtocol.recovery_actions(after_amo, 1_000),
        {:dispatch_alo, alo_send}
      )

      after_alo = apply_plan!(store, EffectProtocol.plan_complete_alo(after_amo, alo_send.id))

      assert_immediate_step(
        EffectProtocol.recovery_actions(after_alo, 1_000),
        {:dispatch_alo, telem}
      )

      after_telem = apply_plan!(store, EffectProtocol.plan_complete_alo(after_alo, telem.id))
      {_id, 4, _snapshot, []} = after_telem
      assert EffectProtocol.recovery_actions(after_telem, 1_000) == %{step: :done}
    end

    test "planted off+timer/:next fails Store.load; protocol raises on the planted row" do
      store = ETS.new()
      off = snap(0, engine: {:off, :planned})
      timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 1_500)
      nxt = intent(0, {:next, :go})
      plant(store, :door, 1, off, [timer, nxt])

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)

      planted = planted_row(store, :door)

      assert_raise ArgumentError, ~r/cannot schedule deferred/, fn ->
        EffectProtocol.recovery_actions(planted, 1_000)
      end
    end

    test "planted off mixed with immediates and timer fails Store.load" do
      store = ETS.new()
      off = snap(0, engine: {:off, :planned})
      amo_send = amo(0, {:send, :mailbox, :y})
      timer = intent(0, {:after, :shot, 1_000, :fired}, due_at: 1_500)
      plant(store, :door, 1, off, [timer, amo_send])

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
    end

    test "loaded off with empty pending is :done" do
      {_store, row} = persist([], engine: {:off, :planned})
      actions = EffectProtocol.recovery_actions(row, 1_000)
      refute_flat_after_commit(actions)
      assert actions == %{step: :done}
    end

    test "running with no immediate returns deferred actions, including empty" do
      {_store, row} = persist([])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions == %{step: :deferred, actions: []}
    end

    test "running recovery defers timers only after the immediate CAS" do
      expired = intent(0, {:after, 50, :soon}, due_at: 100)
      named = intent(0, {:after, :beat, 5_000, :ping}, due_at: 9_000)
      nxt = intent(0, {:next, :go})
      send_i = alo(0, {:send, :mailbox, :y})
      {store, row} = persist([expired, send_i, named, nxt])

      assert_immediate_step(EffectProtocol.recovery_actions(row, 1_000), {:dispatch_alo, send_i})

      after_send = apply_plan!(store, EffectProtocol.plan_complete_alo(row, send_i.id))
      deferred = EffectProtocol.recovery_actions(after_send, 1_000)
      assert deferred.step == :deferred
      assert deferred.actions == [{:deliver_expired, expired}]
      refute Enum.any?(deferred.actions, &match?({:arm_timer, ^named, _}, &1))
      refute Enum.any?(deferred.actions, &match?({:queue_next, ^nxt}, &1))
    end

    test "expired timer is deliver_expired, not arm remaining 0" do
      expired = intent(0, {:after, 50, :soon}, due_at: 100)
      due_now = intent(0, {:after, :n, 10, :now}, due_at: 1_000)
      future = intent(0, {:after, :later, 10, :later}, due_at: 1_001)
      {_store, mixed} = persist([expired, due_now, future])
      mixed_actions = EffectProtocol.recovery_actions(mixed, 1_000)
      assert mixed_actions.step == :deferred
      assert mixed_actions.actions == [{:deliver_expired, expired}]
      refute Enum.any?(mixed_actions.actions, &match?({:arm_timer, _, _}, &1))

      {_store2, due_row} = persist([due_now])
      due_actions = EffectProtocol.recovery_actions(due_row, 1_000)
      assert due_actions.actions == [{:deliver_expired, due_now}]
      refute match?([{:arm_timer, _, 0}], due_actions.actions)

      {_store3, future_row} = persist([future])
      future_actions = EffectProtocol.recovery_actions(future_row, 1_000)
      assert future_actions.actions == [{:arm_timer, future, 1}]
      {:arm_timer, ^future, remaining} = hd(future_actions.actions)
      assert remaining > 0
    end

    test "anonymous after and named-nil after stay distinct" do
      anon = intent(0, {:after, 10, :t}, due_at: 5_000)
      named_nil = intent(0, {:after, nil, 10, :t}, due_at: 5_000)
      refute anon.id === named_nil.id
      refute anon.want === named_nil.want
      {_store, row} = persist([anon, named_nil])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.actions == [{:arm_timer, anon, 4_000}, {:arm_timer, named_nil, 4_000}]
    end
  end

  describe "earliest-immediate is a barrier" do
    test "one CAS step at a time; deferred only after the last immediate" do
      timer = intent(0, {:after, 1_000, :t}, due_at: 2_000)
      nxt = intent(0, {:next, :go})
      first = alo(0, {:send, :one, :a})
      second = amo(0, {:send, :two, :b})
      third = alo(0, {:telemetry, [:crank, :protocol, :drain], %{count: 1}, %{}})
      {store, row} = persist([timer, first, nxt, second, third])

      assert_immediate_step(EffectProtocol.recovery_actions(row, 0), {:dispatch_alo, first})

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row, second.id)
      end

      after_first = apply_plan!(store, EffectProtocol.plan_complete_alo(row, first.id))
      {_id, 2, _, _} = after_first

      assert_immediate_step(
        EffectProtocol.recovery_actions(after_first, 0),
        {:claim_amo, second.id}
      )

      claimed = EffectProtocol.plan_claim_amo(after_first, second.id)
      assert claimed.execute === second
      after_second = apply_plan!(store, claimed)
      {_id, 3, _, _} = after_second

      assert_immediate_step(
        EffectProtocol.recovery_actions(after_second, 0),
        {:dispatch_alo, third}
      )

      after_third = apply_plan!(store, EffectProtocol.plan_complete_alo(after_second, third.id))
      {_id, 4, _, _} = after_third
      deferred = EffectProtocol.recovery_actions(after_third, 0)
      assert deferred.step == :deferred
      assert deferred.actions == [{:queue_next, nxt}]
      refute Enum.any?(deferred.actions, &match?({:arm_timer, ^timer, _}, &1))
    end
  end

  describe "due trigger is a one-step barrier" do
    test "expired A, future B, next C returns only deliver_expired A" do
      expired = intent(0, {:after, 50, :soon}, due_at: 100)
      future = intent(0, {:after, :later, 5_000, :later}, due_at: 9_000)
      nxt = intent(0, {:next, :go})
      {store, row} = persist([expired, future, nxt])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions == %{step: :deferred, actions: [{:deliver_expired, expired}]}
      refute Enum.any?(actions.actions, &match?({:arm_timer, ^future, _}, &1))
      refute Enum.any?(actions.actions, &match?({:queue_next, ^nxt}, &1))
      {_id, version, snapshot, pending} = row
      assert pending == [expired, future, nxt]
      assert Store.load(store, :door) == {:ok, version, snapshot, pending}
    end

    test "future B and next C returns only queue_next C" do
      future = intent(0, {:after, :later, 5_000, :later}, due_at: 9_000)
      nxt = intent(0, {:next, :go})
      {store, row} = persist([future, nxt])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions == %{step: :deferred, actions: [{:queue_next, nxt}]}
      refute Enum.any?(actions.actions, &match?({:arm_timer, ^future, _}, &1))
      {_id, version, snapshot, pending} = row
      assert pending == [future, nxt]
      assert Store.load(store, :door) == {:ok, version, snapshot, pending}
    end

    test "no due trigger batches only future timer arms" do
      first = intent(0, {:after, 10, :a}, due_at: 5_000)
      second = intent(0, {:after, :b, 10, :b}, due_at: 6_000)
      {_store, row} = persist([first, second])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.step == :deferred

      assert actions.actions == [
               {:arm_timer, first, 4_000},
               {:arm_timer, second, 5_000}
             ]

      assert Enum.all?(actions.actions, fn {:arm_timer, _intent, remaining} -> remaining > 0 end)
    end

    test "future then expired delivers the expired and does not arm the prefix" do
      future = intent(0, {:after, :later, 5_000, :later}, due_at: 9_000)
      expired = intent(0, {:after, 50, :soon}, due_at: 100)
      {_store, row} = persist([future, expired])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.actions == [{:deliver_expired, expired}]
      refute Enum.any?(actions.actions, &match?({:arm_timer, ^future, _}, &1))
    end

    test "two expired timers deliver only the first, even if the second deadline is sooner" do
      later_due = intent(0, {:after, 50, :a}, due_at: 800)
      sooner_due = intent(0, {:after, :b, 10, :b}, due_at: 100)
      {_store, row} = persist([later_due, sooner_due])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.actions == [{:deliver_expired, later_due}]
      refute Enum.any?(actions.actions, &match?({:deliver_expired, ^sooner_due}, &1))
    end

    test "two nexts queue only the first" do
      first = intent(0, {:next, :one})
      second = intent(0, {:next, :two})
      {_store, row} = persist([first, second])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.actions == [{:queue_next, first}]
      refute Enum.any?(actions.actions, &match?({:queue_next, ^second}, &1))
    end

    test "due_at equal to now_ms is expired, not a zero-remaining arm" do
      due = intent(0, {:after, 10, :now}, due_at: 1_000)
      future = intent(0, {:after, :later, 10, :later}, due_at: 1_001)
      {_store, row} = persist([due, future])
      actions = EffectProtocol.recovery_actions(row, 1_000)
      assert actions.actions == [{:deliver_expired, due}]
      refute match?([{:arm_timer, _, 0} | _], actions.actions)
      refute Enum.any?(actions.actions, &match?({:arm_timer, ^future, _}, &1))
    end
  end

  describe "identity is ===" do
    test "machine ids 1 and 1.0 are isolated Store rows" do
      one = amo(0, {:send, :mailbox, :a}, machine_id: 1)
      dot = amo(0, {:send, :mailbox, :a}, machine_id: 1.0)
      refute one.id === dot.id

      store = ETS.new()
      snap1 = snap(0, memory: %{k: 1})
      snap_dot = snap(0, memory: %{k: :dot})
      assert {:ok, 1} == Store.commit(store, 1, 0, snap1, [one])
      assert {:ok, 1} == Store.commit(store, 1.0, 0, snap_dot, [dot])

      row1 = reload(store, 1)
      row_dot = reload(store, 1.0)

      plan = EffectProtocol.plan_claim_amo(row1, one.id)
      assert plan.machine_id === 1
      apply_plan!(store, plan)

      {_id, 2, _, []} = reload(store, 1)
      assert {:ok, 1, ^snap_dot, [^dot]} = Store.load(store, 1.0)

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_claim_amo(row_dot, one.id)
      end
    end

    test "visit-2 send must not complete a visit-1 ALO id" do
      want = {:send, :mailbox, :y}
      v1 = alo(1, want)
      v2 = alo(2, want)
      refute v1.id === v2.id
      {_store, row} = persist([v1, v2], visit: 2)

      assert_raise ArgumentError, fn ->
        EffectProtocol.plan_complete_alo(row, v2.id)
      end

      plan = EffectProtocol.plan_complete_alo(row, v1.id)
      assert plan.next_pending == [v2]
    end
  end
end
