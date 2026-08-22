defmodule Crank.Server.Durable.Runtime do
  @moduledoc """
  Pure provenance resolver and deferred-timer compiler.

  Call, cast, and info payloads are domain data, even when they look
  like `{:crank_effect, id, event}`. Only real `:state_timeout`,
  `{:timeout, name}`, and `:internal` envelopes resolve live pending.
  A malformed actual wrapper raises. Identities use `===`.

  `cause/3` distinguishes `:domain`, `:stale`, and `{:delivered, id, event}`.
  Internal delivery matches a live `:next` or a live timer. Immediate
  send and telemetry never resolve as delivered.

  Timer compile diffs authoritative pending. The one-due Protocol
  barrier may omit future `{:arm_timer, _, _}` steps; carried future
  ids still retain. The selected due slot is excluded. New OTP arms
  come only from explicit `{:arm_timer, _, remaining}` steps.
  `{:deliver_expired, intent}` and `{:queue_next, intent}` compile to
  `{:next_event, :internal, {:crank_effect, id, event}}`. A Manual
  clock suppresses OTP arms. This module does not call Store, Clock,
  or Server.
  """

  alias Crank.Recovery.Store

  @type intent :: Store.intent()
  @type cause :: :domain | :stale | {:delivered, term(), term()}
  @type armed :: %{anonymous: term() | nil, named: map()}
  @type compile_action ::
          {:arm_timer, intent(), pos_integer()}
          | {:deliver_expired, intent()}
          | {:queue_next, intent()}

  @doc "Empty armed-slot map."
  @spec new_armed() :: armed()
  def new_armed, do: %{anonymous: nil, named: %{}}

  @doc """
  Provenance for one gen_statem event against live pending.

  Call, cast, and info are `:domain`. A missing id on an actual wrapper
  is `:stale`. A matching live timer or `:next` is `{:delivered, id, event}`.
  A present id whose stored want does not match the envelope raises.
  """
  @spec cause(term(), term(), [intent()]) :: cause()
  def cause(event_type, content, pending) when is_list(pending) do
    case envelope(event_type, content) do
      {:timer, id, event, kind} -> resolve_timer(pending, id, event, kind)
      {:internal, id, event} -> resolve_internal(pending, id, event)
      :domain -> :domain
    end
  end

  @doc """
  Compile Protocol deferred steps against previously armed slots and
  the full live pending list.

  `opts[:clock]` is `:native` (default) or `:manual` / `{Crank.Clock.Manual, _}`.
  """
  @spec compile_arms([compile_action()], armed(), [intent()], keyword()) :: {[term()], armed()}
  def compile_arms(actions, %{anonymous: _, named: named} = armed, pending, opts \\ [])
      when is_list(actions) and is_map(named) and is_list(pending) do
    wanted = wanted_slots(pending, due_ids(actions))
    {cancels, armed} = cancel_removed(armed, wanted)
    nexts = next_events(actions)
    {arms, armed} = emit_arms(actions, armed, otp_arms?(opts))
    {cancels ++ nexts ++ arms, armed}
  end

  defp envelope(:cast, _content), do: :domain
  defp envelope(:info, _content), do: :domain
  defp envelope({:call, _from}, _content), do: :domain

  defp envelope(:state_timeout, {:crank_effect, id, event}) do
    {:timer, id, event, :anonymous}
  end

  defp envelope({:timeout, name}, {:crank_effect, id, event}) do
    {:timer, id, event, {:named, name}}
  end

  defp envelope(:internal, {:crank_effect, id, event}) do
    {:internal, id, event}
  end

  defp envelope(:state_timeout, content), do: malformed(:state_timeout, content)
  defp envelope(:internal, content), do: malformed(:internal, content)
  defp envelope({:timeout, name}, content), do: malformed({:timeout, name}, content)
  defp envelope(_type, _content), do: :domain

  defp malformed(type, content) do
    raise ArgumentError,
          "Durable.Runtime actual #{inspect(type)} content is not {:crank_effect, id, event}, " <>
            "got: #{inspect(content)}"
  end

  defp resolve_timer(pending, id, event, kind) do
    resolve_present(pending, id, event, fn want -> slot_kind(want) === {:timer, kind} end)
  end

  defp resolve_internal(pending, id, event) do
    resolve_present(pending, id, event, &internal_want?/1)
  end

  defp resolve_present(pending, id, event, accept?) do
    case find_id(pending, id) do
      nil ->
        :stale

      %{want: want} ->
        if accept?.(want) and slot_event(want) === event do
          {:delivered, id, event}
        else
          raise ArgumentError,
                "Durable.Runtime present id does not match envelope, id: #{inspect(id)}, " <>
                  "event: #{inspect(event)}, want: #{inspect(want)}"
        end
    end
  end

  defp find_id(pending, id), do: Enum.find(pending, &(&1.id === id))

  defp internal_want?(want) do
    match?({:timer, _}, slot_kind(want)) or slot_kind(want) === :next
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

  defp due_ids(actions) do
    Enum.flat_map(actions, fn
      {:deliver_expired, %{id: id}} -> [id]
      {:queue_next, %{id: id}} -> [id]
      _other -> []
    end)
  end

  defp wanted_slots(pending, exclude) do
    Enum.reduce(pending, %{anonymous: nil, named: %{}}, fn intent, acc ->
      put_wanted(acc, intent, exclude)
    end)
  end

  defp put_wanted(acc, %{id: id, want: {:after, ms, _}}, exclude) when is_integer(ms) do
    if excluded?(exclude, id), do: acc, else: %{acc | anonymous: id}
  end

  defp put_wanted(acc, %{id: id, want: {:after, name, ms, _}}, exclude) when is_integer(ms) do
    if excluded?(exclude, id) do
      acc
    else
      %{acc | named: Map.put(acc.named, name, id)}
    end
  end

  defp put_wanted(acc, _intent, _exclude), do: acc

  defp excluded?(exclude, id), do: Enum.any?(exclude, &(&1 === id))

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

    kept_named =
      armed.named
      |> Enum.filter(fn {name, id} -> Map.get(wanted.named, name) === id end)
      |> Map.new()

    armed = %{
      anonymous: if(wanted.anonymous === armed.anonymous, do: armed.anonymous, else: nil),
      named: kept_named
    }

    {anon ++ named, armed}
  end

  defp next_events(actions) do
    Enum.flat_map(actions, fn
      {:deliver_expired, %{id: id, want: want}} ->
        [{:next_event, :internal, {:crank_effect, id, slot_event(want)}}]

      {:queue_next, %{id: id, want: want}} ->
        [{:next_event, :internal, {:crank_effect, id, slot_event(want)}}]

      _other ->
        []
    end)
  end

  defp emit_arms(actions, armed, otp?) do
    Enum.reduce(actions, {[], armed}, fn action, {acc, armed} ->
      case emit_arm(action, armed, otp?) do
        {:skip, armed} -> {acc, armed}
        {:action, gen, armed} -> {acc ++ [gen], armed}
      end
    end)
  end

  defp emit_arm({:arm_timer, %{id: id, want: {:after, ms, event}}, remaining}, armed, true)
       when is_integer(ms) and remaining > 0 do
    if armed.anonymous === id do
      {:skip, armed}
    else
      gen = {:state_timeout, remaining, {:crank_effect, id, event}}
      {:action, gen, %{armed | anonymous: id}}
    end
  end

  defp emit_arm(
         {:arm_timer, %{id: id, want: {:after, name, ms, event}}, remaining},
         armed,
         true
       )
       when is_integer(ms) and remaining > 0 do
    if Map.get(armed.named, name) === id do
      {:skip, armed}
    else
      gen = {{:timeout, name}, remaining, {:crank_effect, id, event}}
      {:action, gen, %{armed | named: Map.put(armed.named, name, id)}}
    end
  end

  defp emit_arm(_action, armed, _otp?), do: {:skip, armed}

  defp otp_arms?(opts) do
    case Keyword.get(opts, :clock, :native) do
      :manual -> false
      {Crank.Clock.Manual, _} -> false
      _other -> true
    end
  end
end
