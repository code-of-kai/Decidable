defmodule Crank.Server.EffectProtocol do
  @moduledoc """
  Pure post-entry protocol over an authoritative Store row.

  `base` is `{machine_id, version, snapshot, pending}`: the `machine_id`
  passed to `Crank.Recovery.Store.load/2` plus that call's
  `{:ok, version, snapshot, pending}`. Loaded `version` is a positive
  integer. Snapshot is the codec map; pending is the four-key live list
  (`id`, `want`, `due_at`, `delivery`). Identities compare with `===`
  (`1` and `1.0` are distinct). `Store.load/2` already ran `Store.validate/3`;
  this module does not call it again.

  Claim and complete proposals carry that row's CAS identity
  (`machine_id`, `expected_version`) plus `snapshot` and `next_pending`.
  `execute` on an AMO claim is legal only after

      Store.commit(store, machine_id, expected_version, snapshot, next_pending)

  returns `{:ok, _}`. This module does not call `Store.commit/5`, does
  not call `Clock`, does not mint from `wants`, and does not return
  `after_commit`. Entry success does not unlock AMO.

  Recovery returns one earliest-immediate step. AMO recovery is
  `{:claim_amo, id}` only: the executable want is `plan_claim_amo/2`'s
  `execute`, legal after that proposal commits. ALO recovery is
  `{:dispatch_alo, intent}` because ALO executes before completion CAS.
  After a successful claim or complete CAS, the caller advances the
  trusted base locally from `{returned_version, proposal.snapshot,
  proposal.next_pending}` and recomputes. It does not reload: a load
  can observe a competing writer's newer row and turn a fenced process
  into a second actor.

  With no immediate left and `engine: :running`, recovery then takes one
  earliest due trigger from the same pre-turn pending: `:next` is always
  due; a timer is due when `due_at <= now_ms`. That step is
  `{:deliver_expired, intent}` or `{:queue_next, intent}` alone. Future
  timer arms (`{:arm_timer, intent, remaining}` with `remaining > 0`)
  batch only when no due trigger remains. After a delivered trigger the
  caller turn-CAS, advances the trusted base locally from that proposal,
  and recomputes before any tail action from the previous pending. `Store.load/2` already rejects timer / `:next` on
  `engine: {:off, _}`. Handing such a corrupt row in anyway is not a
  protocol path: this module raises rather than arming or omitting them.
  This module does not dispatch. AMO CAS-before-dispatch and ALO
  dispatch-before-CAS are Server integration orderings. Live `turn/2`
  does not call this. Does not wire Server.
  """

  alias Crank.Recovery.Store

  @type intent :: Store.intent()
  @type snapshot :: Store.snapshot()

  @typedoc """
  Loaded row: `load/2`'s machine id plus `{:ok, version, snapshot, pending}`
  with `version > 0`.
  """
  @type base :: {Store.machine_id(), pos_integer(), snapshot(), [intent()]}

  @type claim :: %{
          machine_id: Store.machine_id(),
          expected_version: pos_integer(),
          snapshot: snapshot(),
          next_pending: [intent()],
          execute: intent()
        }

  @type complete :: %{
          machine_id: Store.machine_id(),
          expected_version: pos_integer(),
          snapshot: snapshot(),
          next_pending: [intent()]
        }

  @type deferred_step ::
          {:arm_timer, intent(), pos_integer()}
          | {:deliver_expired, intent()}
          | {:queue_next, intent()}

  @type recovery ::
          %{step: {:claim_amo, term()}}
          | %{step: {:dispatch_alo, intent()}}
          | %{step: :deferred, actions: [deferred_step()]}
          | %{step: :done}

  @doc """
  Remove exactly the earliest AMO immediate (`id === id`) and return the
  CAS payload plus the intent that becomes legal to dispatch after that
  CAS. Raises if `id` is not that earliest AMO immediate.
  """
  @spec plan_claim_amo(base(), term()) :: claim()
  def plan_claim_amo(base, id) do
    {machine_id, version, snapshot, next_pending, intent} =
      take_earliest(base, id, :at_most_once, :plan_claim_amo)

    %{
      machine_id: machine_id,
      expected_version: version,
      snapshot: snapshot,
      next_pending: next_pending,
      execute: intent
    }
  end

  @doc """
  Remove exactly the earliest ALO immediate after the caller has already
  dispatched it. Same earliest-immediate barrier and `===` id. No execute
  payload: ALO unlock is dispatch-then-CAS, not claim-then-dispatch.
  """
  @spec plan_complete_alo(base(), term()) :: complete()
  def plan_complete_alo(base, id) do
    {machine_id, version, snapshot, next_pending, _intent} =
      take_earliest(base, id, :at_least_once, :plan_complete_alo)

    %{
      machine_id: machine_id,
      expected_version: version,
      snapshot: snapshot,
      next_pending: next_pending
    }
  end

  @doc """
  One recovery step from authoritative pending only. `now_ms` is the
  caller's clock reading; this function does not call `Clock`.

  Earliest send/telemetry in declaration order is a barrier: skip
  `{:after, _}` and `{:next, _}` rows, then take that one intent (`===`).
  Later immediates wait until the caller commits, advances the trusted
  base locally, and recomputes.

    * AMO immediate: `%{step: {:claim_amo, id}}` (no want; execute is on the claim plan)
    * ALO immediate: `%{step: {:dispatch_alo, intent}}` (no deferred)
    * no immediate, `engine: :running`: `%{step: :deferred, actions: [...]}`.
      One earliest due trigger is a barrier: `:next` is always due; a timer
      is due when `due_at <= now_ms`. That actions list is then only
      `{:deliver_expired, intent}` or `{:queue_next, intent}`. Future
      timer arms batch only when no due trigger remains.
    * no immediate, `engine: {:off, _}`, empty pending: `%{step: :done}`
    * no immediate, `engine: {:off, _}`, leftover timer / `:next`: error
      (corrupt; `Store.load/2` already failed)
  """
  @spec recovery_actions(base(), integer()) :: recovery()
  def recovery_actions(base, now_ms) when is_integer(now_ms) do
    {_machine_id, _version, snapshot, pending} = unpack!(base)
    recover(snapshot, pending, now_ms)
  end

  def recovery_actions(_base, now_ms) do
    raise ArgumentError,
          "EffectProtocol.recovery_actions now_ms must be an integer, got: #{inspect(now_ms)}"
  end

  defp take_earliest(base, id, delivery, name) do
    {machine_id, version, snapshot, pending} = unpack!(base)
    {prefix, rest} = Enum.split_while(pending, &skip_immediate?/1)

    case rest do
      [%{delivery: ^delivery} = intent | tail] ->
        if intent.id === id do
          {machine_id, version, snapshot, prefix ++ tail, intent}
        else
          raise ArgumentError,
                "EffectProtocol.#{name} id must be the earliest immediate (===), " <>
                  "expected #{inspect(intent.id)}, got: #{inspect(id)}"
        end

      [%{id: found} = intent | _] ->
        if found === id do
          raise ArgumentError,
                "EffectProtocol.#{name} id is not the earliest #{delivery} immediate, " <>
                  "got: #{inspect(intent)}"
        else
          raise ArgumentError,
                "EffectProtocol.#{name} id must be the earliest immediate (===), " <>
                  "expected #{inspect(found)}, got: #{inspect(id)}"
        end

      [] ->
        raise ArgumentError,
              "EffectProtocol.#{name} has no immediate in pending, got id: #{inspect(id)}"
    end
  end

  defp unpack!({machine_id, version, snapshot, pending})
       when is_integer(version) and version > 0 and is_map(snapshot) and is_list(pending) do
    {machine_id, version, snapshot, pending}
  end

  defp unpack!(other) do
    raise ArgumentError,
          "EffectProtocol base is {machine_id, version, snapshot, pending} from Store.load/2 " <>
            "(version > 0), got: #{inspect(other)}"
  end

  defp recover(snapshot, pending, now_ms) do
    case Enum.drop_while(pending, &skip_immediate?/1) do
      [intent | _] ->
        %{step: immediate_step(intent)}

      [] ->
        deferred_or_done(snapshot, pending, now_ms)
    end
  end

  defp immediate_step(%{delivery: :at_most_once, id: id}), do: {:claim_amo, id}
  defp immediate_step(%{delivery: :at_least_once} = intent), do: {:dispatch_alo, intent}

  defp immediate_step(intent) do
    raise ArgumentError,
          "EffectProtocol.recovery_actions immediate is not AMO or ALO, got: #{inspect(intent)}"
  end

  defp deferred_or_done(%{engine: :running}, pending, now_ms) do
    %{step: :deferred, actions: deferred_actions(pending, now_ms)}
  end

  defp deferred_or_done(%{engine: {:off, _}}, [], _now_ms), do: %{step: :done}

  defp deferred_or_done(%{engine: {:off, _}} = snapshot, leftover, _now_ms) do
    raise ArgumentError,
          "EffectProtocol.recovery_actions engine #{inspect(snapshot.engine)} " <>
            "cannot schedule deferred timer/:next, got: #{inspect(leftover)}"
  end

  defp deferred_or_done(snapshot, _pending, _now_ms) do
    raise ArgumentError,
          "EffectProtocol snapshot requires engine :running or {:off, reason}, " <>
            "got: #{inspect(snapshot)}"
  end

  defp skip_immediate?(%{want: {:after, _, _}}), do: true
  defp skip_immediate?(%{want: {:after, _, _, _}}), do: true
  defp skip_immediate?(%{want: {:next, _}}), do: true
  defp skip_immediate?(%{want: _}), do: false

  defp deferred_actions(pending, now_ms) do
    case Enum.drop_while(pending, &future_timer?(&1, now_ms)) do
      [intent | _] -> [due_step(intent, now_ms)]
      [] -> Enum.map(pending, &arm_future(&1, now_ms))
    end
  end

  defp future_timer?(%{want: {:after, _, _}, due_at: due_at}, now_ms)
       when is_integer(due_at) do
    due_at > now_ms
  end

  defp future_timer?(%{want: {:after, _, _, _}, due_at: due_at}, now_ms)
       when is_integer(due_at) do
    due_at > now_ms
  end

  defp future_timer?(%{want: {:next, _}}, _now_ms), do: false

  defp due_step(%{want: {:after, _, _}, due_at: due_at} = intent, now_ms)
       when is_integer(due_at) and due_at <= now_ms do
    {:deliver_expired, intent}
  end

  defp due_step(%{want: {:after, _, _, _}, due_at: due_at} = intent, now_ms)
       when is_integer(due_at) and due_at <= now_ms do
    {:deliver_expired, intent}
  end

  defp due_step(%{want: {:next, _}} = intent, _now_ms) do
    {:queue_next, intent}
  end

  defp arm_future(%{want: {:after, _, _}, due_at: due_at} = intent, now_ms)
       when is_integer(due_at) and due_at > now_ms do
    {:arm_timer, intent, due_at - now_ms}
  end

  defp arm_future(%{want: {:after, _, _, _}, due_at: due_at} = intent, now_ms)
       when is_integer(due_at) and due_at > now_ms do
    {:arm_timer, intent, due_at - now_ms}
  end
end
