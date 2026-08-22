defmodule Crank.Server.EffectPlan do
  @moduledoc """
  Structured create and turn plans from a `%Crank{}` plus the
  authoritative live pending list.

  Public API:

    * `plan_create/4`: Store.load returned `:not_found`
    * `plan_turn/4`: base is `{machine_id, version, snapshot, pending}`
      from that load

  The plan is the CAS proposal:

      %{
        machine_id: machine_id,
        expected_version: version,
        snapshot: snapshot,
        next_pending: [intent]
      }

  `expected_version` is `0` on create and the loaded version (`> 0`) on
  turn. The caller compare-and-sets with

      Store.commit(store, machine_id, expected_version, snapshot, next_pending)

  Immediate drain and AMO/ALO unlock are `Crank.Server.EffectProtocol`
  after a successful entry CAS. This module does not emit Store deltas,
  does not call `Store.commit/5`, does not return executable intents, and
  does not put `drain` or `after_commit` on the plan. Live `turn/2` does
  not call this. Does not wire Server.

  Machine arguments are `%Crank{}`. Convert with
  `Crank.snapshot(machine) |> Store.snapshot!/1`. The loaded base snapshot
  is already an exact Store map.

  Cause is shell metadata `:none | {:delivered, id, event}`. Server
  timeout/internal clauses resolve a live `{:crank_effect, id, event}`
  wrapper against the stored intent and pass `{:delivered, id, event}`.
  Call/cast/info pass `:none`. The planner verifies `id` is a live
  `:on_transition` timer or `:next` and that `event` matches the stored
  want by `===` before removal. Raw wrappers and domain events are
  rejected.

  Timer fold is last-writer on anonymous and same-name (`===`) arms.
  `{:cancel, name}` is a fold operator, not a stored intent. After that
  fold, duplicate send, telemetry, and `:next` in the newly entered visit
  raise. New identities are `Journal.effect_id/3` only, and only on
  create or visit+1.
  """

  alias Crank.Journal
  alias Crank.Recovery.Store

  @immediate_delivery [:at_least_once, :at_most_once]

  @type intent :: Store.intent()

  @type plan :: %{
          machine_id: Store.machine_id(),
          expected_version: Store.version(),
          snapshot: Store.snapshot(),
          next_pending: [intent()]
        }

  @type base :: {Store.machine_id(), pos_integer(), Store.snapshot(), [intent()]}

  @type cause :: :none | {:delivered, Journal.effect_id(), term()}

  @type ctx :: %{
          optional(:now_ms) => integer(),
          optional(:delivery) => :at_least_once | :at_most_once
        }

  @doc """
  First persist of a machine that `Store.load/2` has not seen.

  The first argument is `:not_found`. Visit 0 and `engine: :running` only.
  Does not infer create from visit 0 plus empty pending.
  """
  @spec plan_create(:not_found, Store.machine_id(), Crank.t(), term()) :: plan()
  def plan_create(:not_found, machine_id, %Crank{} = machine, ctx) do
    snapshot = store_snapshot(machine)
    assert_create!(snapshot)
    folded = fold_and_unique!(machine.wants)
    now_ms = ctx_now_ms(ctx)
    delivery = ctx_delivery(ctx)
    intents = mint_all(folded, machine_id, 0, now_ms, delivery)
    finish(machine_id, 0, snapshot, intents)
  end

  def plan_create(:not_found, _machine_id, other, _ctx) do
    raise ArgumentError,
          "EffectPlan.plan_create requires %Crank{}, got: #{inspect(other)}"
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

    * visit+1, running: read `%Crank{}.wants`; a visit-2 send does not
      erase a visit-1 at-least-once row still in pending
    * same visit, running: do not read wants; consume `cause` only when
      it is `{:delivered, id, event}` for a live timer or `:next`
    * off: do not read wants; drop timer / `:next`; keep send / telemetry
    * same/off reject forged module, visit, or state changes
  """
  @spec plan_turn(base(), Crank.t(), cause(), term()) :: plan()
  def plan_turn({machine_id, version, snapshot, pending}, %Crank{} = new_machine, cause, ctx)
      when is_integer(version) and version > 0 do
    snapshot = Store.snapshot!(snapshot)
    {snapshot, pending} = store_row!(machine_id, snapshot, pending)
    new_snapshot = store_snapshot(new_machine)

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

  def plan_turn({_machine_id, version, _snapshot, _pending}, other, _cause, _ctx)
      when is_integer(version) and version > 0 do
    raise ArgumentError,
          "EffectPlan.plan_turn requires %Crank{}, got: #{inspect(other)}"
  end

  def plan_turn(other, _new_machine, _cause, _ctx) do
    raise ArgumentError,
          "EffectPlan.plan_turn base is {machine_id, version, snapshot, pending} from Store.load/2 (version > 0), got: #{inspect(other)}"
  end

  defp plan_advance(
         machine_id,
         version,
         pending,
         new_snapshot,
         %Crank{} = new_machine,
         cause,
         ctx
       ) do
    pending = consume_cause!(pending, cause)
    folded = fold_and_unique!(new_machine.wants)
    visit = new_snapshot.visit_seq
    cancelled = cancelled_names(new_machine.wants)
    replacements = replacement_names(folded, machine_id, visit)
    carried = drop_old_on_advance(pending, cancelled, replacements)
    now_ms = ctx_now_ms(ctx)
    delivery = ctx_delivery(ctx)
    fresh = mint_all(folded, machine_id, visit, now_ms, delivery)
    finish(machine_id, version, new_snapshot, carried ++ fresh)
  end

  defp finish(machine_id, expected_version, snapshot, next_pending) do
    {snapshot, next_pending} = store_row!(machine_id, snapshot, next_pending)

    %{
      machine_id: machine_id,
      expected_version: expected_version,
      snapshot: snapshot,
      next_pending: next_pending
    }
  end

  defp store_snapshot(%Crank{} = machine) do
    machine
    |> Crank.snapshot()
    |> Store.snapshot!()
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

  @spec raise_frontier(term(), term()) :: no_return()
  defp raise_frontier(previous, visit) do
    raise ArgumentError,
          "EffectPlan.plan_turn visit frontier allows same, visit+1, or same-visit off, got previous_visit: #{inspect(previous)}, visit_seq: #{inspect(visit)}"
  end

  @spec fold_and_unique!(term()) :: list()
  defp fold_and_unique!(wants) do
    folded = wants |> wants!() |> fold_wants()

    # Last-writer already collapsed timer targets. Remaining send,
    # telemetry, and :next must be unique so Journal.effect_id/3 is
    # well-defined for this visit.
    folded
    |> Enum.reject(&timeout_want?/1)
    |> Journal.assert_unique_wants!()

    folded
  end

  @dialyzer {:nowarn_function, wants!: 1}
  @spec wants!(term()) :: list()
  defp wants!(wants) when is_list(wants), do: wants

  defp wants!(other) do
    raise ArgumentError, "EffectPlan wants must be a list, got: #{inspect(other)}"
  end

  defp fold_wants(wants) when is_list(wants) do
    wants
    |> Enum.reduce([], &fold_one/2)
    |> Enum.reverse()
  end

  defp consume_cause!(pending, :none), do: pending

  defp consume_cause!(pending, {:delivered, id, event}) do
    case Enum.split_with(pending, &(&1.id === id)) do
      {[%{want: want, delivery: delivery} = intent], rest} ->
        if delivery === :on_transition and trigger_want?(want) and trigger_event?(want, event) do
          rest
        else
          raise ArgumentError,
                "EffectPlan.plan_turn delivered cause is not a live timer/:next trigger, got: #{inspect(intent)} event: #{inspect(event)}"
        end

      {[], _rest} ->
        raise ArgumentError,
              "EffectPlan.plan_turn delivered id is not live, got: #{inspect(id)}"

      {taken, _rest} ->
        raise ArgumentError,
              "EffectPlan pending duplicate id (===), got: #{inspect(Enum.map(taken, & &1.id))}"
    end
  end

  defp consume_cause!(_pending, other) do
    raise ArgumentError,
          "EffectPlan cause is :none | {:delivered, id, event}, got: #{inspect(other)}"
  end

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
        track_cancel(item, acc)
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

  defp mint_all(folded, machine_id, visit, now_ms, delivery) do
    Enum.map(folded, fn want ->
      id = Journal.effect_id(machine_id, visit, want)
      mint(want, id, now_ms, delivery)
    end)
  end

  defp mint(want, id, now_ms, immediate_delivery) do
    %{
      id: id,
      want: want,
      due_at: due_at!(want, now_ms),
      delivery: delivery_for(want, immediate_delivery)
    }
  end

  defp due_at!({:after, ms, _event}, now_ms) when is_integer(ms) and ms >= 0 do
    require_now_ms!(now_ms) + ms
  end

  defp due_at!({:after, _name, ms, _event}, now_ms) when is_integer(ms) and ms >= 0 do
    require_now_ms!(now_ms) + ms
  end

  defp due_at!({:send, _dest, _message}, _now_ms), do: nil
  defp due_at!({:telemetry, _name, _measurements, _metadata}, _now_ms), do: nil
  defp due_at!({:next, _event}, _now_ms), do: nil

  defp due_at!(other, _now_ms) do
    raise ArgumentError, "unknown want: #{inspect(other)}"
  end

  defp require_now_ms!(now_ms) when is_integer(now_ms), do: now_ms

  defp require_now_ms!(_now_ms) do
    raise ArgumentError, "EffectPlan requires ctx.now_ms to arm a timeout"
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

  @spec ctx_now_ms(term()) :: integer() | nil
  defp ctx_now_ms(ctx) when is_map(ctx) do
    if Map.has_key?(ctx, :now) do
      raise ArgumentError, "EffectPlan ctx.now_ms is the clock key, not :now"
    end

    case Map.fetch(ctx, :now_ms) do
      {:ok, now_ms} when is_integer(now_ms) ->
        now_ms

      {:ok, other} ->
        raise ArgumentError, "EffectPlan ctx.now_ms must be an integer, got: #{inspect(other)}"

      :error ->
        nil
    end
  end

  defp ctx_now_ms(other) do
    raise ArgumentError, "EffectPlan ctx must be a map, got: #{inspect(other)}"
  end

  defp ctx_delivery(ctx) when is_map(ctx) do
    case Map.fetch(ctx, :delivery) do
      {:ok, mode} when mode in @immediate_delivery ->
        mode

      {:ok, other} ->
        raise ArgumentError,
              "EffectPlan ctx.delivery must be :at_least_once or :at_most_once, got: #{inspect(other)}"

      :error ->
        :at_least_once
    end
  end

  defp timeout_want?(want), do: anonymous_timeout?(want) or named_timeout?(want)

  defp anonymous_timeout?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp anonymous_timeout?(_), do: false

  defp named_timeout?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp named_timeout?(_), do: false

  defp timeout_name({:after, name, ms, _event}) when is_integer(ms) and ms >= 0, do: name

  defp immediate_intent?(%{want: want}), do: immediate_want?(want)

  defp immediate_want?({:send, _, _}), do: true
  defp immediate_want?({:telemetry, _, _, _}), do: true
  defp immediate_want?(_want), do: false

  defp fold_one({:cancel, name}, acc) do
    drop_key(acc, {:named, name})
  end

  defp fold_one(want, acc) do
    [want | drop_key(acc, writer_key(want))]
  end

  defp drop_key(acc, :keep), do: acc

  defp drop_key(acc, key) do
    Enum.reject(acc, fn want -> writer_key(want) === key end)
  end

  defp writer_key({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: :anonymous

  defp writer_key({:after, name, ms, _event}) when is_integer(ms) and ms >= 0 do
    {:named, name}
  end

  defp writer_key(_want), do: :keep
end
