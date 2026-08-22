defmodule Crank.Server.Durable.Transaction do
  @moduledoc """
  Store CAS and one-step immediate drain for Durable.

  `commit_entry/2` builds the next trusted base locally from the
  successful version and the proposal. It never reloads. A conflict is
  `{:shutdown, {:crank_store_conflict, machine_id, expected}}` with no
  retry and no tail.

  Drain is one recovery step at a time. AMO is claim CAS then dispatch.
  ALO is dispatch then complete CAS. This module does not call Clock or
  Server and does not wire the adapter.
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

  @doc """
  Commit a plan and return the local next base. Never reloads.
  """
  @spec commit_entry(Store.t(), plan()) :: {:ok, base()} | conflict()
  def commit_entry(store, plan) when is_map(plan) do
    case Store.commit(
           store,
           plan.machine_id,
           plan.expected_version,
           plan.snapshot,
           plan.next_pending
         ) do
      {:ok, version} ->
        {:ok, {plan.machine_id, version, plan.snapshot, plan.next_pending}}

      {:error, :conflict} ->
        {:shutdown, {:crank_store_conflict, plan.machine_id, plan.expected_version}}
    end
  end

  @doc """
  Drain live immediates one CAS at a time. `dispatch` receives an intent.
  Returns `{:ok, base, deferred_actions}` or a conflict shutdown.
  """
  @spec drain_immediate(Store.t(), base(), integer(), (Store.intent() -> term())) ::
          {:ok, base(), [EffectProtocol.deferred_step()]} | conflict()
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
    dispatch.(intent)
    plan = EffectProtocol.plan_complete_alo(base, intent.id)

    case commit_entry(store, plan) do
      {:ok, next} ->
        drain_immediate(store, next, now_ms, dispatch)

      other ->
        other
    end
  end
end
