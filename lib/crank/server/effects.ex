defmodule Crank.Server.Effects do
  @moduledoc false
  # Interprets a wants list against a journal, clock, and delivery mode.
  # Returns gen_statem actions plus pending-effect metadata the adapter
  # holds until the effect is actually delivered (timeouts, :next events).
  #
  # Pending is keyed by effect id, not by gen_statem event shape. Two
  # distinct wants that share a payload (for example `{:next, :tick}` and
  # `{:after, 0, :tick}`) must not clobber each other. The adapter wraps
  # timeout and internal payloads as `{:crank_effect, id, event}` and
  # unwraps before `turn/3`.

  alias Crank.Journal

  @type pending_entry :: %{
          optional(:deadline) => integer(),
          optional(:want) => Crank.want(),
          id: Journal.effect_id(),
          event: term(),
          kind: :internal | :state | {:named, term()}
        }

  @type pending :: %{optional(Journal.effect_id()) => pending_entry()}

  @type envelope :: {:crank_effect, Journal.effect_id(), term()}

  @type ctx :: %{
          journal: Journal.t() | nil,
          id: term(),
          visit_seq: non_neg_integer(),
          delivery: :at_least_once | :at_most_once,
          clock: Crank.Clock.t()
        }

  @spec interpret([Crank.want()], ctx()) :: {[term()], pending()}
  def interpret(wants, ctx) do
    Journal.assert_unique_wants!(wants)

    Enum.reduce(wants, {[], %{}}, fn want, {actions, pending} ->
      {new_actions, new_pending} = interpret_one(want, ctx)
      {actions ++ new_actions, Map.merge(pending, new_pending)}
    end)
  end

  @doc """
  Adapter-private gen_statem payload. `turn/3` never sees this wrapper.
  """
  @spec envelope(pending_entry()) :: envelope()
  def envelope(%{id: id, event: event}), do: {:crank_effect, id, event}

  @spec envelope(Journal.effect_id(), term()) :: envelope()
  def envelope(id, event), do: {:crank_effect, id, event}

  @spec unwrap(envelope()) :: {Journal.effect_id(), term()}
  def unwrap({:crank_effect, id, event}), do: {id, event}

  @doc """
  Marks a delivered timeout or internal event as fired in the journal and
  drops it from `pending`.
  """
  @spec note_delivered(pending(), Journal.effect_id(), Journal.t() | nil) :: pending()
  def note_delivered(pending, id, journal) do
    case Map.pop(pending, id) do
      {nil, rest} ->
        rest

      {%{id: ^id}, rest} ->
        Journal.record_fired(journal, id)
        rest
    end
  end

  @doc """
  Pending timeouts whose deadline is `<= now`. Used by `sync_clock` and by
  resume when the clock is manual.
  """
  @spec expired(ctx(), pending()) :: [pending_entry()]
  def expired(ctx, pending) do
    now = Crank.Clock.unix_ms(ctx.clock)

    pending
    |> Map.values()
    |> Enum.filter(fn
      %{deadline: deadline} -> deadline <= now
      _ -> false
    end)
  end

  @doc """
  Drops named-timeout entries that `actions` cancel (and tombstones them
  in the journal), then merges `new`. Same effect id keeps the old
  deadline. Same name with a new id replaces the prior named row;
  gen_statem replaces the timer by name the same way.
  """
  @spec apply_pending(pending(), [term()], pending(), Journal.t() | nil) :: pending()
  def apply_pending(old, actions, new, journal \\ nil) do
    old
    |> drop_cancels(actions, journal)
    |> merge_keep_deadline(new)
    |> drop_replaced_named(new, journal)
  end

  @doc """
  Resume planning: merge restored pending with current wants, then emit
  exactly one delivery action per remaining effect id.

  Same-id redeclaration keeps the restored deadline. Timer and internal
  actions from `interpret/2` are not kept, so they cannot double-arm.
  Cancel actions from current wants are kept.
  """
  @spec plan_resume(pending(), [Crank.want()], ctx()) :: {[term()], pending()}
  def plan_resume(restored, wants, ctx) when is_map(restored) and is_list(wants) do
    {want_actions, declared} = interpret(wants, ctx)
    pending = apply_pending(restored, want_actions, declared, ctx.journal)

    cancels =
      Enum.filter(want_actions, fn
        {{:timeout, _}, :cancel} -> true
        _ -> false
      end)

    {cancels ++ rearm(pending, ctx), pending}
  end

  # Same effect id: current wants re-declares the timer. Keep the restored
  # deadline so remaining time is not reset to the original duration.
  defp merge_keep_deadline(old, new) do
    Map.merge(old, new, fn _id, old_e, new_e ->
      case old_e do
        %{deadline: deadline} -> Map.put(new_e, :deadline, deadline)
        _ -> new_e
      end
    end)
  end

  # Same name, new effect id: replace. Same name, same id: keep (already
  # merged). Named rows not in `new` stay so restored undeclared timers
  # still re-arm.
  defp drop_replaced_named(merged, new, journal) do
    replacements =
      for {_id, %{kind: {:named, name}, id: id}} <- new, into: %{} do
        {name, id}
      end

    {dropped, kept} =
      Enum.split_with(merged, fn
        {_id, %{kind: {:named, name}, id: id}} ->
          case replacements do
            %{^name => ^id} -> false
            %{^name => _other} -> true
            _ -> false
          end

        _ ->
          false
      end)

    Enum.each(dropped, fn {id, _entry} ->
      Journal.record_fired(journal, id)
      Journal.delete_deadline(journal, id)
    end)

    Map.new(kept)
  end

  defp drop_cancels(pending, actions, journal) do
    Enum.reduce(actions, pending, fn
      {{:timeout, name}, :cancel}, acc -> cancel_named(acc, name, journal)
      _, acc -> acc
    end)
  end

  defp cancel_named(pending, name, journal) do
    {dropped, kept} =
      Enum.split_with(pending, fn
        {_id, %{kind: {:named, ^name}}} -> true
        _ -> false
      end)

    Enum.each(dropped, fn {id, _entry} ->
      Journal.record_fired(journal, id)
      Journal.delete_deadline(journal, id)
    end)

    Map.new(kept)
  end

  @doc """
  gen_statem actions that re-arm already-pending timeouts after resume.
  Does not write new journal deadlines. Manual clocks emit no timer
  actions; `sync_clock` delivers from `pending`.
  """
  @spec rearm(pending(), ctx()) :: [term()]
  def rearm(pending, ctx) when is_map(pending) do
    Enum.flat_map(pending, fn
      {_id, %{id: id, event: event, kind: kind, deadline: deadline}} ->
        remaining = max(deadline - Crank.Clock.unix_ms(ctx.clock), 0)
        timeout_actions(ctx, kind, id, event, remaining)

      {_id, %{id: id, event: event, kind: :internal}} ->
        if Journal.fired?(ctx.journal, id) do
          []
        else
          [{:next_event, :internal, envelope(id, event)}]
        end

      _ ->
        []
    end)
  end

  defp interpret_one({:send, dest, msg} = want, ctx) do
    fire_side_effect(want, ctx, fn -> send(dest, msg) end)
  end

  defp interpret_one({:telemetry, name, measurements, metadata} = want, ctx)
       when is_list(name) and is_map(measurements) and is_map(metadata) do
    fire_side_effect(want, ctx, fn -> :telemetry.execute(name, measurements, metadata) end)
  end

  defp interpret_one({:next, event} = want, ctx) do
    id = Journal.effect_id(ctx.id, ctx.visit_seq, want)

    if Journal.fired?(ctx.journal, id) do
      {[], %{}}
    else
      pending = %{id => %{id: id, want: want, event: event, kind: :internal}}
      {[{:next_event, :internal, envelope(id, event)}], pending}
    end
  end

  defp interpret_one({:after, ms, event} = want, ctx)
       when is_integer(ms) and ms >= 0 do
    arm_timeout(want, ctx, :state, event, ms)
  end

  defp interpret_one({:after, name, ms, event} = want, ctx)
       when is_integer(ms) and ms >= 0 do
    arm_timeout(want, ctx, {:named, name}, event, ms)
  end

  defp interpret_one({:cancel, name}, _ctx) do
    {[{{:timeout, name}, :cancel}], %{}}
  end

  defp interpret_one(other, _ctx) do
    raise ArgumentError, "unknown want: #{inspect(other)}"
  end

  defp fire_side_effect(want, ctx, fun) do
    id = Journal.effect_id(ctx.id, ctx.visit_seq, want)

    if Journal.fired?(ctx.journal, id) do
      {[], %{}}
    else
      case ctx.delivery do
        :at_most_once ->
          Journal.record_fired(ctx.journal, id)
          fun.()

        :at_least_once ->
          fun.()
          Journal.record_fired(ctx.journal, id)
      end

      {[], %{}}
    end
  end

  defp arm_timeout(want, ctx, kind, event, ms) do
    id = Journal.effect_id(ctx.id, ctx.visit_seq, want)

    if Journal.fired?(ctx.journal, id) do
      {[], %{}}
    else
      deadline =
        case Journal.get_deadline(ctx.journal, id) do
          {:ok, stored} ->
            stored

          :error ->
            computed = Crank.Clock.unix_ms(ctx.clock) + ms
            Journal.put_deadline(ctx.journal, id, computed)
            computed
        end

      remaining = max(deadline - Crank.Clock.unix_ms(ctx.clock), 0)

      # Immediate delivery is injected as an internal event. Keep kind
      # `:internal` so a later `:next` does not treat it as a live timer.
      pending_kind = if remaining == 0, do: :internal, else: kind

      pending = %{
        id => %{id: id, want: want, deadline: deadline, event: event, kind: pending_kind}
      }

      actions = timeout_actions(ctx, kind, id, event, remaining)
      {actions, pending}
    end
  end

  defp timeout_actions(ctx, kind, id, event, remaining) do
    payload = envelope(id, event)

    cond do
      remaining == 0 ->
        [{:next_event, :internal, payload}]

      manual_clock?(ctx) ->
        []

      kind == :state ->
        [{:state_timeout, remaining, payload}]

      match?({:named, _}, kind) ->
        {:named, name} = kind
        [{{:timeout, name}, remaining, payload}]

      # `kind` is `:internal`: `arm_timeout/5` decided this effect fires
      # immediately and stored it with the deadline it was measured against.
      # `rearm/2` matches any pending entry carrying a deadline, so it arrives
      # here — and `remaining` is positive again only when the clock moved
      # backwards since, either corrected locally or because the snapshot was
      # written by a node running ahead.
      #
      # Deliver immediately rather than arming a timer. The decision to fire
      # now was already taken and journalled; re-arming would resurrect a timer
      # that never existed and delay an effect the machine believes it has
      # already scheduled. Without this clause the cond had no match and the
      # resume crashed with CondClauseError — on the durable restart path,
      # which is precisely where this code exists to work.
      true ->
        [{:next_event, :internal, payload}]
    end
  end

  defp manual_clock?(%{clock: {Crank.Clock.Manual, _}}), do: true
  defp manual_clock?(_), do: false
end
