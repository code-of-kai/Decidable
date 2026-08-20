defmodule Crank.Server.Effects do
  @moduledoc false
  # Interprets a wants list against a journal, clock, and delivery mode.
  # Returns gen_statem actions plus pending-effect metadata the adapter
  # holds until the effect is actually delivered (timeouts, :next events).

  alias Crank.Journal

  @type pending_key ::
          {:internal, term()}
          | {:state_timeout, term()}
          | {:named_timeout, term(), term()}

  @type pending_entry :: %{
          optional(:id) => Journal.effect_id(),
          optional(:deadline) => integer(),
          event: term(),
          kind: :internal | :state | {:named, term()}
        }

  @type ctx :: %{
          journal: Journal.t() | nil,
          id: term(),
          visit_seq: non_neg_integer(),
          delivery: :at_least_once | :at_most_once,
          clock: Crank.Clock.t()
        }

  @spec interpret([Crank.want()], ctx()) ::
          {[term()], %{pending_key() => pending_entry()}}
  def interpret(wants, ctx) do
    Journal.assert_unique_wants!(wants)

    Enum.reduce(wants, {[], %{}}, fn want, {actions, pending} ->
      {new_actions, new_pending} = interpret_one(want, ctx)
      {actions ++ new_actions, Map.merge(pending, new_pending)}
    end)
  end

  @doc """
  Marks a delivered timeout or internal event as fired in the journal and
  drops it from `pending`.
  """
  @spec note_delivered(
          %{optional(pending_key()) => pending_entry()},
          pending_key(),
          Journal.t() | nil
        ) ::
          %{optional(pending_key()) => pending_entry()}
  def note_delivered(pending, key, journal) do
    case Map.pop(pending, key) do
      {nil, rest} ->
        rest

      {%{id: id}, rest} ->
        Journal.record_fired(journal, id)
        rest
    end
  end

  @doc """
  Pending timeouts whose deadline is `<= now`. Used by `sync_clock` and by
  resume when the clock is manual.
  """
  @spec expired(ctx(), %{optional(pending_key()) => pending_entry()}) :: [pending_entry()]
  def expired(ctx, pending) do
    now = Crank.Clock.monotonic(ctx.clock)

    pending
    |> Map.values()
    |> Enum.filter(fn
      %{deadline: deadline} -> deadline <= now
      _ -> false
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
      pending = %{
        {:internal, event} => %{id: id, event: event, kind: :internal}
      }

      {[{:next_event, :internal, event}], pending}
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
            computed = Crank.Clock.monotonic(ctx.clock) + ms
            Journal.put_deadline(ctx.journal, id, computed)
            computed
        end

      remaining = max(deadline - Crank.Clock.monotonic(ctx.clock), 0)

      # Immediate delivery is injected as an internal event, so the pending
      # key must match handle_event(:internal, ...).
      key =
        if remaining == 0 do
          {:internal, event}
        else
          timeout_key(kind, event)
        end

      pending = %{
        key => %{id: id, deadline: deadline, event: event, kind: kind}
      }

      actions = timeout_actions(ctx, kind, event, remaining)
      {actions, pending}
    end
  end

  defp timeout_key(:state, event), do: {:state_timeout, event}
  defp timeout_key({:named, name}, event), do: {:named_timeout, name, event}

  defp timeout_actions(ctx, kind, event, remaining) do
    cond do
      remaining == 0 ->
        [{:next_event, :internal, event}]

      manual_clock?(ctx) ->
        []

      kind == :state ->
        [{:state_timeout, remaining, event}]

      match?({:named, _}, kind) ->
        {:named, name} = kind
        [{{:timeout, name}, remaining, event}]
    end
  end

  defp manual_clock?(%{clock: {Crank.Clock.Manual, _}}), do: true
  defp manual_clock?(_), do: false
end
