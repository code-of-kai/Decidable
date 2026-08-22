defmodule Crank.Server.Durable.Transaction do
  @moduledoc """
  Store CAS and one-step immediate drain for Durable.

  `commit_entry/2` builds the next trusted base locally from the
  successful version and the proposal. It never reloads. Success is
  only `version === expected_version + 1`. A conflict is
  `{:shutdown, {:crank_store_conflict, machine_id, expected}}`. Any
  other backend result is
  `{:shutdown, {:crank_store_error, machine_id, reason}}`. There is no
  retry and no tail.

  Drain is one recovery step at a time. AMO is claim CAS then dispatch.
  ALO computes `plan_complete_alo` before dispatch, then dispatch then
  complete CAS, so a pure invariant failure never sends. This module
  does not call Clock or Server and does not wire the adapter.
  """

  alias Crank.Recovery.Store
  alias Crank.Server.EffectProtocol

  @type base :: EffectProtocol.base()
  @type plan :: %{
          machine_id: Store.machine_id(),
          expected_version: Store.version(),
          snapshot: Store.snapshot(),
          next_pending: [Store.intent()]
        }
  @type conflict :: {:shutdown, {:crank_store_conflict, Store.machine_id(), Store.version()}}
  @type store_error :: {:shutdown, {:crank_store_error, Store.machine_id(), term()}}

  @doc """
  Commit a plan and return the local next base. Never reloads.
  """
  @spec commit_entry(Store.t(), plan()) :: {:ok, base()} | conflict() | store_error()
  def commit_entry(store, plan) when is_map(plan) do
    expected = plan.expected_version

    case Store.commit(
           store,
           plan.machine_id,
           expected,
           plan.snapshot,
           plan.next_pending
         ) do
      {:ok, version} when version === expected + 1 ->
        {:ok, {plan.machine_id, version, plan.snapshot, plan.next_pending}}

      {:ok, version} ->
        {:shutdown, {:crank_store_error, plan.machine_id, {:unexpected_version, version}}}

      {:error, :conflict} ->
        {:shutdown, {:crank_store_conflict, plan.machine_id, expected}}

      {:error, reason} ->
        {:shutdown, {:crank_store_error, plan.machine_id, reason}}

      other ->
        {:shutdown, {:crank_store_error, plan.machine_id, {:unexpected_result, other}}}
    end
  end

  @doc """
  Drain live immediates one CAS at a time. `dispatch` receives an intent.
  Returns `{:ok, base, deferred_actions}` or a conflict/store-error shutdown.
  """
  @spec drain_immediate(Store.t(), base(), integer(), (Store.intent() -> term())) ::
          {:ok, base(), [EffectProtocol.deferred_step()]} | conflict() | store_error()
  def drain_immediate(store, base, now_ms, dispatch)
      when is_integer(now_ms) and is_function(dispatch, 1) do
    case EffectProtocol.recovery_actions(base, now_ms) do
      %{step: {:claim_amo, id}} ->
        claim_amo(store, base, id, now_ms, dispatch)

      %{step: {:dispatch_alo, intent}} ->
        complete_alo(store, base, intent, now_ms, dispatch)

      %{step: :deferred, actions: actions} ->
        {:ok, base, actions}

      %{step: :done} ->
        {:ok, base, []}
    end
  end

  defp claim_amo(store, base, id, now_ms, dispatch) do
    plan = EffectProtocol.plan_claim_amo(base, id)

    case commit_entry(store, plan) do
      {:ok, next} ->
        dispatch.(plan.execute)
        drain_immediate(store, next, now_ms, dispatch)

      other ->
        other
    end
  end

  defp complete_alo(store, base, intent, now_ms, dispatch) do
    plan = EffectProtocol.plan_complete_alo(base, intent.id)
    dispatch.(intent)

    case commit_entry(store, plan) do
      {:ok, next} ->
        drain_immediate(store, next, now_ms, dispatch)

      other ->
        other
    end
  end
end
