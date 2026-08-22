defmodule Crank.Server.Durable.Runtime do
  @moduledoc """
  Pure provenance resolver and deferred-timer compiler.

  Call, cast, and info payloads are domain data, even when they look
  like `{:crank_effect, id, event}`. Only real `:state_timeout`,
  `{:timeout, name}`, and `:internal` envelopes resolve live pending.
  Identities use `===`. A stale id is ignored. A present id whose stored
  want does not match the envelope fails. Named `nil` is `{:timeout, nil}`
  by arity, not an anonymous state timeout.

  Timer compile does not re-arm a carried id. Removed slots emit cancel
  actions. This module does not call Store, Clock, or Server.
  """

  alias Crank.Recovery.Store

  @type intent :: Store.intent()
  @type cause :: :none | {:delivered, term(), term()}
  @type armed :: %{anonymous: term() | nil, named: map()}
  @type arm_action :: {:arm_timer, intent(), pos_integer()}

  @doc "Empty armed-slot map."
  @spec new_armed() :: armed()
  def new_armed, do: %{anonymous: nil, named: %{}}

  @doc """
  Provenance for one gen_statem event against live pending.

  Returns `:none` for domain events and stale ids. Returns
  `{:delivered, id, event}` when the envelope matches a live timer or
  `:next` by `===`. Raises on a present id whose want does not match.
  """
  @spec cause(term(), term(), [intent()]) :: cause()
  def cause(event_type, content, pending) when is_list(pending) do
    case envelope(event_type, content) do
      {:timer, id, event, kind} -> resolve(pending, id, event, {:timer, kind})
      {:next, id, event} -> resolve(pending, id, event, :next)
      :domain -> :none
    end
  end

  @doc """
  Compile `{:arm_timer, intent, remaining}` steps against previously
  armed slots. Carried ids emit nothing. Removed slots cancel.
  """
  @spec compile_arms([arm_action()], armed()) :: {[term()], armed()}
  def compile_arms(actions, %{anonymous: _, named: named} = armed)
      when is_list(actions) and is_map(named) do
    wanted = wanted_slots(actions)
    {cancels, armed} = cancel_removed(armed, wanted)
    {arms, armed} = emit_arms(actions, armed)
    {cancels ++ arms, armed}
  end

  defp envelope(:state_timeout, {:crank_effect, id, event}) do
    {:timer, id, event, :anonymous}
  end

  defp envelope({:timeout, name}, {:crank_effect, id, event}) do
    {:timer, id, event, {:named, name}}
  end

  defp envelope(:internal, {:crank_effect, id, event}) do
    {:next, id, event}
  end

  defp envelope(_type, _content), do: :domain

  defp resolve(pending, id, event, expect) do
    case Enum.find(pending, &(&1.id === id)) do
      nil ->
        :none

      %{want: want} ->
        if slot_kind(want) === expect and slot_event(want) === event do
          {:delivered, id, event}
        else
          raise ArgumentError,
                "Durable.Runtime present id does not match envelope, id: #{inspect(id)}, " <>
                  "event: #{inspect(event)}, want: #{inspect(want)}"
        end
    end
  end

  defp slot_kind({:after, ms, _event}) when is_integer(ms), do: {:timer, :anonymous}

  defp slot_kind({:after, name, ms, _event}) when is_integer(ms),
    do: {:timer, {:named, name}}

  defp slot_kind({:next, _event}), do: :next
  defp slot_kind(_want), do: :other

  defp slot_event({:after, _ms, event}), do: event
  defp slot_event({:after, _name, _ms, event}), do: event
  defp slot_event({:next, event}), do: event
  defp slot_event(_want), do: :not_a_slot

  defp wanted_slots(actions) do
    Enum.reduce(actions, %{anonymous: nil, named: %{}}, fn
      {:arm_timer, %{id: id, want: {:after, ms, _}}, remaining}, acc
      when is_integer(ms) and remaining > 0 ->
        %{acc | anonymous: id}

      {:arm_timer, %{id: id, want: {:after, name, ms, _}}, remaining}, acc
      when is_integer(ms) and remaining > 0 ->
        %{acc | named: Map.put(acc.named, name, id)}

      _other, acc ->
        acc
    end)
  end

  defp cancel_removed(armed, wanted) do
    anon =
      if armed.anonymous != nil and armed.anonymous !== wanted.anonymous do
        [{:state_timeout, :cancel}]
      else
        []
      end

    named =
      Enum.flat_map(armed.named, fn {name, id} ->
        if Map.get(wanted.named, name) === id do
          []
        else
          [{{:timeout, name}, :cancel}]
        end
      end)

    armed = %{
      anonymous: if(wanted.anonymous === armed.anonymous, do: armed.anonymous, else: nil),
      named: Map.take(armed.named, Map.keys(wanted.named))
    }

    {anon ++ named, armed}
  end

  defp emit_arms(actions, armed) do
    Enum.reduce(actions, {[], armed}, fn action, {acc, armed} ->
      case emit_arm(action, armed) do
        {:skip, armed} -> {acc, armed}
        {:action, gen, armed} -> {acc ++ [gen], armed}
      end
    end)
  end

  defp emit_arm({:arm_timer, %{id: id, want: {:after, ms, event}}, remaining}, armed)
       when is_integer(ms) and remaining > 0 do
    if armed.anonymous === id do
      {:skip, armed}
    else
      gen = {:state_timeout, remaining, {:crank_effect, id, event}}
      {:action, gen, %{armed | anonymous: id}}
    end
  end

  defp emit_arm({:arm_timer, %{id: id, want: {:after, name, ms, event}}, remaining}, armed)
       when is_integer(ms) and remaining > 0 do
    if Map.get(armed.named, name) === id do
      {:skip, armed}
    else
      gen = {{:timeout, name}, remaining, {:crank_effect, id, event}}
      {:action, gen, %{armed | named: Map.put(armed.named, name, id)}}
    end
  end
end
