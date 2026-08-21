defmodule Crank.Server.EffectPlan do
  @moduledoc """
  Structured entry and turn plans from a machine image plus the
  authoritative live pending list.

  Public API:

    * `plan_create/4`: Store.load returned `:not_found`
    * `plan_turn/4`: base is `{machine_id, version, snapshot, pending}`
      from that load

  The plan is the CAS bind plus the barrier token:

      %{
        machine_id: machine_id,
        expected_version: version,
        snapshot: snapshot,
        next_pending: [intent],
        drain: :barrier
      }

  `expected_version` is `0` on create and the loaded version (`> 0`) on
  turn. The caller compare-and-sets with

      Store.commit(store, machine_id, expected_version, snapshot, next_pending)

  This module does not emit Store deltas, does not call `Store.commit/5`,
  and does not return executable intents. Immediate drain and AMO/ALO
  unlock are `Crank.Server.EffectProtocol`. Live `turn/2` does not call
  this. Does not wire Server.

  Consumption is only a verified shell envelope `{:crank_effect, id, event}`
  for a live timer or `:next`. A user event, including `{:done, id, result}`
  and a bare id-shaped tuple, consumes nothing.

  Timer fold is last-writer on anonymous and same-name (`===`) arms.
  `{:cancel, name}` is a fold operator, not a stored intent. After that
  fold, duplicate send, telemetry, and `:next` in the newly entered visit
  raise. New identities are `Journal.effect_id/3` only, and only on
  create or visit+1.
  """

  alias Crank.Journal
  alias Crank.Recovery.Store

  @immediate_delivery [:at_least_once, :at_most_once]
  @intent_keys [:id, :want, :due_at, :delivery]

  @type intent :: Store.intent()

  @type plan :: %{
          machine_id: Store.machine_id(),
          expected_version: Store.version(),
          snapshot: Store.snapshot(),
          next_pending: [intent()],
          drain: :barrier
        }

  @type base :: {Store.machine_id(), pos_integer(), Store.snapshot(), [intent()]}

  @type ctx :: %{
          optional(:now) => integer(),
          optional(:delivery) => :at_least_once | :at_most_once
        }

  @spec fold_wants([Crank.want() | map()]) :: [Crank.want() | map()]
  def fold_wants(wants) when is_list(wants) do
    wants
    |> Enum.reduce([], &fold_one/2)
    |> Enum.reverse()
  end

  @doc """
  First persist of a machine that `Store.load/2` has not seen.

  The first argument is `:not_found`. Visit 0 and `engine: :running` only.
  Does not infer create from visit 0 plus empty pending.
  """
  @spec plan_create(:not_found, Store.machine_id(), Crank.t() | map(), ctx() | keyword()) ::
          plan()
  def plan_create(:not_found, machine_id, machine, ctx) do
    snapshot = machine_snapshot(machine)
    assert_create!(snapshot)
    folded = fold_and_unique!(machine_wants(machine))
    now = ctx_now(ctx)
    delivery = ctx_delivery(ctx)
    intents = mint_all(folded, machine_id, 0, now, delivery)
    finish(machine_id, 0, snapshot, intents)
  end

  def plan_create(other, _machine_id, _machine, _ctx) do
    raise ArgumentError,
          "EffectPlan.plan_create requires :not_found, got: #{inspect(other)}"
  end

  @doc """
  Next persist after an authoritative load.

  `base` is `{machine_id, version, snapshot, pending}`: the `machine_id`
  passed to `Store.load/2` plus that call's
  `{:ok, version, snapshot, pending}`.

    * visit+1, running: read new wants; a visit-2 send does not erase a
      visit-1 at-least-once row still in pending
    * same visit, running: do not read or validate wants; consume `cause`
      only when it is `{:crank_effect, id, event}` for a live timer or `:next`
    * off: do not read wants; drop timer / `:next`; keep send / telemetry
    * same/off reject forged module, visit, or state changes
  """
  @spec plan_turn(base(), Crank.t() | map(), term(), ctx() | keyword()) :: plan()
  def plan_turn({machine_id, version, snapshot, pending}, new_machine, cause, ctx)
      when is_integer(version) and version > 0 do
    snapshot = Store.snapshot!(snapshot)
    pending = pending!(pending)
    {snapshot, pending} = store_row!(machine_id, snapshot, pending)
    new_snapshot = machine_snapshot(new_machine)

    case classify(snapshot, new_snapshot) do
      :advance ->
        plan_advance(machine_id, version, pending, new_snapshot, new_machine, cause, ctx)

      :same ->
        finish(machine_id, version, new_snapshot, consume_cause!(pending, cause))

      :off ->
        kept = Enum.filter(consume_cause!(pending, cause), &immediate_intent?/1)
        finish(machine_id, version, new_snapshot, kept)
    end
  end

  def plan_turn(other, _new_machine, _cause, _ctx) do
    raise ArgumentError,
          "EffectPlan.plan_turn base is {machine_id, version, snapshot, pending} from Store.load/2 (version > 0), got: #{inspect(other)}"
  end

  defp plan_advance(machine_id, version, pending, new_snapshot, new_machine, cause, ctx) do
    pending = consume_cause!(pending, cause)
    wants = machine_wants(new_machine)
    folded = fold_and_unique!(wants)
    visit = new_snapshot.visit_seq
    cancelled = cancelled_names(wants)
    replacements = replacement_names(folded, machine_id, visit)
    carried = drop_old_on_advance(pending, cancelled, replacements)
    now = ctx_now(ctx)
    delivery = ctx_delivery(ctx)
    fresh = mint_all(folded, machine_id, visit, now, delivery)
    finish(machine_id, version, new_snapshot, carried ++ fresh)
  end

  defp finish(machine_id, expected_version, snapshot, next_pending) do
    {snapshot, next_pending} = store_row!(machine_id, snapshot, next_pending)
    entry(machine_id, expected_version, snapshot, next_pending)
  end

  defp entry(machine_id, expected_version, snapshot, next_pending) do
    %{
      machine_id: machine_id,
      expected_version: expected_version,
      snapshot: snapshot,
      next_pending: next_pending,
      drain: :barrier
    }
  end

  # Machine images carry `wants` (and the struct tag). Loaded Store rows are
  # already the five codec keys; extra keys there are a snapshot! reject.
  defp machine_snapshot(machine) when is_map(machine) do
    Store.snapshot!(Map.take(machine, [:module, :state, :memory, :visit_seq, :engine]))
  end

  defp machine_snapshot(other) do
    Store.snapshot!(other)
  end

  defp store_row!(machine_id, snapshot, pending) do
    case Store.validate(machine_id, snapshot, pending) do
      {:ok, snapshot, pending} ->
        {snapshot, pending}

      {:error, reason} ->
        raise ArgumentError,
              "EffectPlan row rejected by Store.validate/3, got: #{inspect(reason)}"
    end
  end

  defp assert_create!(%{visit_seq: 0, engine: :running}), do: :ok

  defp assert_create!(snapshot) do
    raise ArgumentError,
          "EffectPlan.plan_create allows visit 0 and engine :running, got: #{inspect(snapshot)}"
  end

  defp classify(%{module: prev}, %{module: next}) when prev !== next do
    raise ArgumentError,
          "EffectPlan.plan_turn rejects module change, got #{inspect(prev)} -> #{inspect(next)}"
  end

  defp classify(%{engine: {:off, reason}}, new_snapshot) do
    raise ArgumentError,
          "EffectPlan.plan_turn rejects a stopped machine, got engine: {:off, #{inspect(reason)}} -> #{inspect(new_snapshot.engine)}"
  end

  defp classify(
         %{visit_seq: prev, engine: :running} = old,
         %{visit_seq: next, engine: :running} = new
       )
       when is_integer(prev) and prev >= 0 and is_integer(next) and next >= 0 do
    cond do
      next === prev + 1 ->
        :advance

      next === prev ->
        reject_forged_state!(old, new)
        :same

      true ->
        raise_frontier(prev, next)
    end
  end

  defp classify(
         %{visit_seq: prev, engine: :running} = old,
         %{visit_seq: next, engine: {:off, _}} = new
       )
       when is_integer(prev) and prev >= 0 and is_integer(next) and next >= 0 do
    if next === prev do
      reject_forged_state!(old, new)
      :off
    else
      raise_frontier(prev, next)
    end
  end

  defp classify(previous, next) do
    raise_frontier(previous.visit_seq, next.visit_seq)
  end

  defp reject_forged_state!(%{state: prev}, %{state: next}) when prev === next, do: :ok

  defp reject_forged_state!(old, new) do
    raise ArgumentError,
          "EffectPlan.plan_turn same-visit/off rejects state change, got #{inspect(old.state)} -> #{inspect(new.state)}"
  end

  defp raise_frontier(previous, visit) do
    raise ArgumentError,
          "EffectPlan.plan_turn visit frontier allows same, visit+1, or same-visit off, got previous_visit: #{inspect(previous)}, visit_seq: #{inspect(visit)}"
  end

  defp machine_wants(%{wants: wants}) when is_list(wants), do: wants

  defp machine_wants(other) do
    raise ArgumentError,
          "EffectPlan machine wants must be a list, got: #{inspect(other)}"
  end

  defp fold_and_unique!(wants) do
    folded =
      wants
      |> wants!()
      |> fold_wants()
      |> Enum.map(&declaration/1)

    # Last-writer already collapsed timer targets. Remaining send,
    # telemetry, and :next must be unique so Journal.effect_id/3 is
    # well-defined for this visit.
    folded
    |> Enum.reject(&timeout_want?/1)
    |> Journal.assert_unique_wants!()

    folded
  end

  defp wants!(wants) when is_list(wants), do: wants

  defp wants!(other) do
    raise ArgumentError, "EffectPlan wants must be a list, got: #{inspect(other)}"
  end

  defp pending!(pending) when is_list(pending) do
    pending
    |> Enum.reduce({[], MapSet.new()}, &take_pending/2)
    |> finish_pending()
  end

  defp pending!(other) do
    raise ArgumentError,
          "EffectPlan pending must be a list in declaration order, got: #{inspect(other)}"
  end

  defp take_pending(%{want: {:cancel, _name}} = entry, _acc) do
    raise ArgumentError,
          "{:cancel, name} is a fold operator, not a stored intent, got: #{inspect(entry)}"
  end

  defp take_pending(intent, {acc, seen}) do
    intent = live_intent!(intent)

    if MapSet.member?(seen, intent.id) do
      raise ArgumentError,
            "EffectPlan pending duplicate id (===), got: #{inspect(intent.id)}"
    else
      {[intent | acc], MapSet.put(seen, intent.id)}
    end
  end

  defp finish_pending({acc, _seen}), do: Enum.reverse(acc)

  defp live_intent!(%{id: _id, want: want, due_at: due_at, delivery: delivery} = intent) do
    extras = Map.drop(intent, @intent_keys)

    cond do
      map_size(extras) > 0 ->
        raise ArgumentError,
              "EffectPlan pending requires exactly :id, :want, :due_at, :delivery, got: #{inspect(intent)}"

      not dispatchable_want?(want) ->
        raise ArgumentError,
              "EffectPlan pending want is not dispatchable, got: #{inspect(intent)}"

      not valid_due_at?(want, due_at) ->
        raise ArgumentError,
              "EffectPlan pending due_at does not match want, got: #{inspect(intent)}"

      not valid_delivery?(want, delivery) ->
        raise ArgumentError,
              "EffectPlan pending delivery does not match want, got: #{inspect(intent)}"

      true ->
        %{id: intent.id, want: want, due_at: due_at, delivery: delivery}
    end
  end

  defp live_intent!(other) do
    raise ArgumentError,
          "EffectPlan pending entry requires :id, :want, :due_at, :delivery, got: #{inspect(other)}"
  end

  # Adapter timeout / :next delivery is {:crank_effect, id, event}. A user
  # event, including {:done, id, result} and a bare id-shaped tuple, is not
  # envelope metadata and consumes nothing.
  defp consume_cause!(pending, {:crank_effect, id, event}) do
    case Enum.split_with(pending, &(&1.id === id)) do
      {[%{want: want} = intent], rest} ->
        if trigger_want?(want) and trigger_event?(want, event) do
          rest
        else
          raise ArgumentError,
                "EffectPlan.plan_turn cause envelope is not a live timer/:next trigger, got: #{inspect(intent)}"
        end

      {[], _rest} ->
        raise ArgumentError,
              "EffectPlan.plan_turn cause envelope id is not live, got: #{inspect(id)}"

      {taken, _rest} ->
        raise ArgumentError,
              "EffectPlan pending duplicate id (===), got: #{inspect(Enum.map(taken, & &1.id))}"
    end
  end

  defp consume_cause!(pending, _cause), do: pending

  defp trigger_want?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp trigger_want?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp trigger_want?({:next, _event}), do: true
  defp trigger_want?(_want), do: false

  defp trigger_event?({:after, _ms, expected}, event), do: expected === event
  defp trigger_event?({:after, _name, _ms, expected}, event), do: expected === event
  defp trigger_event?({:next, expected}, event), do: expected === event
  defp trigger_event?(_want, _event), do: false

  defp cancelled_names(wants) do
    {cancels, _armed} =
      Enum.reduce(wants, {MapSet.new(), MapSet.new()}, fn item, acc ->
        track_cancel(declaration(item), acc)
      end)

    cancels
  end

  defp track_cancel({:cancel, name}, {cancels, armed}) do
    {MapSet.put(cancels, name), MapSet.delete(armed, name)}
  end

  defp track_cancel({:after, name, ms, _event}, {cancels, armed})
       when is_integer(ms) and ms >= 0 do
    {MapSet.delete(cancels, name), MapSet.put(armed, name)}
  end

  defp track_cancel(_want, acc), do: acc

  defp replacement_names(folded, machine_id, visit) do
    for want <- folded, named_timeout?(want), into: %{} do
      {timeout_name(want), Journal.effect_id(machine_id, visit, want)}
    end
  end

  defp drop_old_on_advance(pending, cancelled, replacements) do
    Enum.reject(pending, &drop_old?(&1, cancelled, replacements))
  end

  defp drop_old?(intent, cancelled, replacements) do
    want = intent.want

    anonymous_timeout?(want) or
      (named_timeout?(want) and MapSet.member?(cancelled, timeout_name(want))) or
      (named_timeout?(want) and replaced?(intent, replacements))
  end

  defp replaced?(%{id: id, want: want}, replacements) do
    name = timeout_name(want)

    case replacements do
      %{^name => new_id} -> not (new_id === id)
      _ -> false
    end
  end

  defp mint_all(folded, machine_id, visit, now, delivery) do
    Enum.map(folded, fn want ->
      id = Journal.effect_id(machine_id, visit, want)
      mint!(want, id, now, delivery)
    end)
  end

  defp mint!(want, id, now, immediate_delivery) do
    intent = %{
      id: id,
      want: want,
      due_at: due_at!(want, now),
      delivery: delivery_for(want, immediate_delivery)
    }

    live_intent!(intent)
  end

  defp due_at!({:after, ms, _event}, now) when is_integer(ms) and ms >= 0 do
    require_now!(now) + ms
  end

  defp due_at!({:after, _name, ms, _event}, now) when is_integer(ms) and ms >= 0 do
    require_now!(now) + ms
  end

  defp due_at!({:send, _dest, _message}, _now), do: nil
  defp due_at!({:telemetry, _name, _measurements, _metadata}, _now), do: nil
  defp due_at!({:next, _event}, _now), do: nil

  defp due_at!(other, _now) do
    raise ArgumentError, "unknown want: #{inspect(other)}"
  end

  defp require_now!(now) when is_integer(now), do: now

  defp require_now!(_now) do
    raise ArgumentError, "EffectPlan requires ctx.now to arm a timeout"
  end

  defp delivery_for({:after, _, _}, _immediate), do: :on_transition
  defp delivery_for({:after, _, _, _}, _immediate), do: :on_transition
  defp delivery_for({:next, _}, _immediate), do: :on_transition

  defp delivery_for({:send, _, _}, delivery) when delivery in @immediate_delivery do
    delivery
  end

  defp delivery_for({:telemetry, _, _, _}, delivery) when delivery in @immediate_delivery do
    delivery
  end

  defp ctx_now(ctx) do
    case ctx_fetch(ctx, :now) do
      {:ok, now} when is_integer(now) ->
        now

      {:ok, other} ->
        raise ArgumentError, "EffectPlan ctx.now must be an integer, got: #{inspect(other)}"

      :error ->
        nil
    end
  end

  defp ctx_delivery(ctx) do
    case ctx_fetch(ctx, :delivery) do
      {:ok, mode} when mode in @immediate_delivery ->
        mode

      {:ok, other} ->
        raise ArgumentError,
              "EffectPlan ctx.delivery must be :at_least_once or :at_most_once, got: #{inspect(other)}"

      :error ->
        :at_least_once
    end
  end

  defp ctx_fetch(ctx, key) when is_map(ctx), do: Map.fetch(ctx, key)
  defp ctx_fetch(ctx, key) when is_list(ctx), do: Keyword.fetch(ctx, key)

  defp ctx_fetch(ctx, _key) do
    raise ArgumentError,
          "EffectPlan ctx must be a map or keyword list, got: #{inspect(ctx)}"
  end

  defp dispatchable_want?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp dispatchable_want?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp dispatchable_want?({:send, dest, _message}), do: valid_send_dest?(dest)

  defp dispatchable_want?({:telemetry, name, measurements, metadata})
       when is_map(measurements) and is_map(metadata) do
    nonempty_atom_name?(name)
  end

  defp dispatchable_want?({:next, _event}), do: true
  defp dispatchable_want?(_), do: false

  defp valid_send_dest?(dest) when is_atom(dest), do: true
  defp valid_send_dest?({name, node}) when is_atom(name) and is_atom(node), do: true
  defp valid_send_dest?(_dest), do: false

  defp nonempty_atom_name?([head | tail]) when is_atom(head), do: proper_atom_tail?(tail)
  defp nonempty_atom_name?(_name), do: false

  defp proper_atom_tail?([]), do: true
  defp proper_atom_tail?([head | tail]) when is_atom(head), do: proper_atom_tail?(tail)
  defp proper_atom_tail?(_other), do: false

  defp valid_due_at?({:after, ms, _event}, due_at) when is_integer(ms) and ms >= 0 do
    is_integer(due_at)
  end

  defp valid_due_at?({:after, _name, ms, _event}, due_at) when is_integer(ms) and ms >= 0 do
    is_integer(due_at)
  end

  defp valid_due_at?(_want, nil), do: true
  defp valid_due_at?(_want, _due_at), do: false

  defp valid_delivery?({:after, _, _}, :on_transition), do: true
  defp valid_delivery?({:after, _, _, _}, :on_transition), do: true
  defp valid_delivery?({:next, _}, :on_transition), do: true

  defp valid_delivery?({:send, _, _}, delivery) when delivery in @immediate_delivery, do: true

  defp valid_delivery?({:telemetry, _, _, _}, delivery) when delivery in @immediate_delivery,
    do: true

  defp valid_delivery?(_want, _delivery), do: false

  defp timeout_want?(want), do: anonymous_timeout?(want) or named_timeout?(want)

  defp anonymous_timeout?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp anonymous_timeout?(_), do: false

  defp named_timeout?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp named_timeout?(_), do: false

  defp timeout_name({:after, name, ms, _event}) when is_integer(ms) and ms >= 0, do: name

  defp immediate_intent?(%{want: want}), do: immediate_want?(want)

  defp immediate_want?({:send, _, _}), do: true

  defp immediate_want?({:telemetry, name, measurements, metadata})
       when is_list(name) and is_map(measurements) and is_map(metadata) do
    true
  end

  defp immediate_want?(_want), do: false

  defp fold_one({:cancel, name}, acc) do
    drop_key(acc, {:named, name})
  end

  defp fold_one(%{want: {:cancel, name}}, acc) do
    drop_key(acc, {:named, name})
  end

  defp fold_one(item, acc) do
    [item | drop_key(acc, writer_key(declaration(item)))]
  end

  defp drop_key(acc, :keep), do: acc

  defp drop_key(acc, key) do
    Enum.reject(acc, fn item -> writer_key(declaration(item)) === key end)
  end

  defp declaration(%{want: want}), do: want
  defp declaration(want), do: want

  defp writer_key({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: :anonymous

  defp writer_key({:after, name, ms, _event}) when is_integer(ms) and ms >= 0 do
    {:named, name}
  end

  defp writer_key(_want), do: :keep
end
