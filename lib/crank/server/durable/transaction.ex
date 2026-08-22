defmodule Crank.Server.Durable.Transaction do
  @moduledoc """
  Store CAS and one-step immediate drain for Durable.

  `commit_entry/2` builds the next trusted base locally from the
  successful version and the proposal. It never reloads. Success is
  only `version === expected_version + 1`. The only shutdown class is
  an explicit returned CAS conflict:
  `{:shutdown, {:crank_store_conflict, machine_id, expected}}`.
  Bogus success, generic `{:error, reason}`, and malformed results are
  `{:error, {:crank_store_error, machine_id, reason}}`. Raise, throw,
  and exit from the Store callback are
  `{:error, {:crank_store_callback_failure, op, machine_id, kind, reason}}`.
  Those errors are not shutdown, so a transient child can restart.

  Drain walks immediates only and returns the newest base. It does not
  sample time or compile deferred timer actions. Adapter supplies `now_ms`
  to Protocol after drain. AMO is claim CAS then dispatch. ALO computes
  `plan_complete_alo` before dispatch, then dispatch then complete CAS.
  This module does not call Clock or Server and does not wire the adapter.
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
  @type store_error ::
          {:error, {:crank_store_error, Store.machine_id(), term()}}
          | {:error,
             {:crank_store_callback_failure, :commit | :load, Store.machine_id(), atom(), term()}}

  @doc """
  Load a row into a local base. Never treats a callback crash as shutdown.
  """
  @spec load_entry(Store.t(), Store.machine_id()) ::
          :not_found | {:ok, base()} | {:error, term()} | store_error()
  def load_entry(store, id) do
    classify_load(id, catch_store(:load, id, fn -> Store.load(store, id) end))
  end

  @doc """
  Commit a plan and return the local next base. Never reloads.
  """
  @spec commit_entry(Store.t(), plan()) :: {:ok, base()} | conflict() | store_error()
  def commit_entry(store, plan) when is_map(plan) do
    expected = plan.expected_version
    id = plan.machine_id

    result =
      catch_store(:commit, id, fn ->
        Store.commit(store, id, expected, plan.snapshot, plan.next_pending)
      end)

    classify_commit(id, expected, plan, result)
  end

  @doc """
  Drain live immediates one CAS at a time. `dispatch` receives an intent.
  Returns the newest base. Does not compile deferred timer actions.
  """
  @spec drain_immediate(Store.t(), base(), (Store.intent() -> term())) ::
          {:ok, base()} | conflict() | store_error()
  def drain_immediate(store, base, dispatch) when is_function(dispatch, 1) do
    case immediate_step(base) do
      {:claim_amo, id} ->
        claim_amo(store, base, id, dispatch)

      {:dispatch_alo, intent} ->
        complete_alo(store, base, intent, dispatch)

      :quiescent ->
        {:ok, base}
    end
  end

  defp classify_commit(id, expected, plan, {:ok, version}) when version === expected + 1 do
    {:ok, {id, version, plan.snapshot, plan.next_pending}}
  end

  defp classify_commit(id, _expected, _plan, {:ok, version}) do
    {:error, {:crank_store_error, id, {:unexpected_version, version}}}
  end

  defp classify_commit(id, expected, _plan, {:error, :conflict}) do
    {:shutdown, {:crank_store_conflict, id, expected}}
  end

  defp classify_commit(
         _id,
         _expected,
         _plan,
         {:error, {:crank_store_callback_failure, _, _, _, _}} = error
       ) do
    error
  end

  defp classify_commit(id, _expected, _plan, {:error, reason}) do
    {:error, {:crank_store_error, id, reason}}
  end

  defp classify_commit(id, _expected, _plan, other) do
    {:error, {:crank_store_error, id, {:unexpected_result, other}}}
  end

  defp classify_load(_id, :not_found), do: :not_found

  defp classify_load(id, {:ok, version, snapshot, pending}) do
    {:ok, {id, version, snapshot, pending}}
  end

  defp classify_load(_id, {:error, {:crank_store_callback_failure, _, _, _, _}} = error) do
    error
  end

  defp classify_load(id, {:error, reason}) do
    {:error, {:crank_store_error, id, reason}}
  end

  defp classify_load(id, other) do
    {:error, {:crank_store_error, id, {:unexpected_result, other}}}
  end

  defp immediate_step(base) do
    case EffectProtocol.recovery_actions(base, 0) do
      %{step: {:claim_amo, id}} -> {:claim_amo, id}
      %{step: {:dispatch_alo, intent}} -> {:dispatch_alo, intent}
      %{step: :deferred} -> :quiescent
      %{step: :done} -> :quiescent
    end
  end

  defp claim_amo(store, base, id, dispatch) do
    plan = EffectProtocol.plan_claim_amo(base, id)

    case commit_entry(store, plan) do
      {:ok, next} ->
        dispatch.(plan.execute)
        drain_immediate(store, next, dispatch)

      other ->
        other
    end
  end

  defp complete_alo(store, base, intent, dispatch) do
    plan = EffectProtocol.plan_complete_alo(base, intent.id)
    dispatch.(intent)

    case commit_entry(store, plan) do
      {:ok, next} ->
        drain_immediate(store, next, dispatch)

      other ->
        other
    end
  end

  defp catch_store(op, id, fun) do
    fun.()
  catch
    kind, reason ->
      {:error, {:crank_store_callback_failure, op, id, kind, reason}}
  end
end
