defmodule Crank.Server.Durable.Adapter do
  @moduledoc false
  # Internal gen_statem. Public callers use Crank.Server.Durable and Crank.Server.

  alias Crank.Recovery.Store
  alias Crank.Server.Durable.Runtime
  alias Crank.Server.Durable.Transaction
  alias Crank.Server.EffectPlan
  alias Crank.Server.EffectProtocol

  @behaviour :gen_statem

  @type t :: %__MODULE__{
          store: Store.t(),
          clock: Crank.Clock.t(),
          delivery: :at_least_once | :at_most_once,
          base: EffectProtocol.base(),
          machine: Crank.t(),
          armed: Runtime.armed()
        }

  defstruct [:store, :clock, :delivery, :base, :machine, :armed]

  @impl :gen_statem
  def callback_mode, do: :handle_event_function

  @doc false
  def normalize_clock({mod, state}) when is_atom(mod), do: {mod, state}
  def normalize_clock(Crank.Clock.Native), do: {Crank.Clock.Native, nil}
  def normalize_clock(pid) when is_pid(pid), do: {Crank.Clock.Manual, pid}

  @doc false
  def normalize_delivery(mode) when mode in [:at_least_once, :at_most_once], do: mode

  def normalize_delivery(other) do
    raise ArgumentError,
          "Crank.Server.Durable :delivery must be :at_least_once or :at_most_once, got: #{inspect(other)}"
  end

  @impl :gen_statem
  def init(arg) do
    case boot(arg) do
      {:ok, data, actions} -> {:ok, data.machine.state, data, actions}
      :ignore -> :ignore
      {:stop, reason} -> {:stop, reason}
    end
  end

  @impl :gen_statem
  def handle_event({:call, from}, {:"$crank_turn", event}, _state, data) do
    handle_domain(event, data, from: from, reply: :reading, cause: :none)
  end

  def handle_event({:call, from}, {:"$crank_turn_engine", event}, _state, data) do
    handle_domain(event, data, from: from, reply: :with_engine, cause: :none)
  end

  def handle_event({:call, from}, :"$crank_reading", _state, data) do
    case guarded(machine_id(data), :reading, fn -> Crank.reading(data.machine) end) do
      {:ok, reading} ->
        {:keep_state_and_data, [{:reply, from, reading}]}

      {:error, reason} ->
        {:stop, reason, data}
    end
  end

  def handle_event({:call, from}, :"$crank_sync_clock", _state, data) do
    case sample_clock(machine_id(data), data.clock) do
      {:ok, fixed_now} ->
        sync_loop(data, from, fixed_now)

      {:error, reason} ->
        {:stop, reason, data}
    end
  end

  def handle_event(:cast, event, _state, data) do
    handle_domain(event, data, cause: :none)
  end

  def handle_event(:info, msg, _state, data) do
    handle_domain(msg, data, cause: :none)
  end

  def handle_event(type, content, _state, data)
      when type in [:state_timeout, :internal] or elem(type, 0) == :timeout do
    case Runtime.cause(type, content, pending(data)) do
      :stale ->
        :keep_state_and_data

      {:delivered, id, event} ->
        handle_domain(event, data, cause: {:delivered, id, event})
    end
  end

  defp boot(%{
         store: store,
         machine_id: id,
         module: module,
         args: args,
         clock: clock,
         delivery: delivery
       }) do
    case Transaction.load_entry(store, id) do
      :not_found ->
        boot_create(store, id, module, args, clock, delivery)

      {:ok, {_id, _version, %{engine: {:off, _}}, _pending} = base} ->
        boot_off(store, base)

      {:ok, {_id, _version, snapshot, _pending} = base} ->
        boot_running(store, id, module, clock, delivery, base, snapshot)

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp boot_create(store, id, module, args, clock, delivery) do
    with {:ok, machine} <- instantiate_machine(id, module, args),
         {:ok, now_ms} <- sample_clock(id, clock),
         plan = EffectPlan.plan_create(:not_found, id, machine, plan_ctx(now_ms, delivery)),
         {:ok, base} <- commit_ok(Transaction.commit_entry(store, plan)) do
      emit(:start, %{module: module, state: machine.state, memory: machine.memory})

      data = %__MODULE__{
        store: store,
        clock: clock,
        delivery: delivery,
        base: base,
        machine: machine,
        armed: Runtime.new_armed()
      }

      finish_init(data)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp boot_running(store, id, module, clock, delivery, base, snapshot) do
    stored = Map.fetch!(snapshot, :module)

    if stored !== module do
      {:stop, {:crank_durable_module_mismatch, id, stored, module}}
    else
      case hydrate_machine(id, snapshot) do
        {:ok, machine} ->
          emit(:resume, %{module: machine.module, state: machine.state, memory: machine.memory})

          data = %__MODULE__{
            store: store,
            clock: clock,
            delivery: delivery,
            base: base,
            machine: machine,
            armed: Runtime.new_armed()
          }

          finish_init(data)

        {:error, reason} ->
          {:stop, reason}
      end
    end
  end

  defp boot_off(store, base) do
    data = %__MODULE__{
      store: store,
      clock: {Crank.Clock.Native, nil},
      delivery: :at_least_once,
      base: base,
      machine: nil,
      armed: Runtime.new_armed()
    }

    case drain(data) do
      {:ok, _data} -> :ignore
      {:error, reason} -> {:stop, reason}
    end
  end

  defp finish_init(data) do
    with {:ok, data} <- drain(data),
         {:ok, now_ms} <- sample_clock(machine_id(data), data.clock),
         {:ok, data, actions} <- compile_deferred(data, now_ms) do
      {:ok, data, actions}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp handle_domain(event, data, opts) do
    from = Keyword.get(opts, :from)
    reply = Keyword.get(opts, :reply, :reading)
    cause = Keyword.get(opts, :cause, :none)
    id = machine_id(data)
    old = data.machine

    with {:ok, new_machine} <- guarded_turn(id, old, event),
         {:ok, reading} <- maybe_reading(from, id, new_machine),
         {:ok, now_ms} <- sample_clock(id, data.clock),
         plan =
           EffectPlan.plan_turn(
             data.base,
             new_machine,
             plan_cause(cause),
             plan_ctx(now_ms, data.delivery)
           ),
         {:ok, base} <- commit_ok(Transaction.commit_entry(data.store, plan)) do
      data = %{data | machine: new_machine, base: base}
      maybe_transition(old, new_machine, event)
      after_cas(data, from, reading, reply)
    else
      {:error, reason} -> {:stop, unwrap_stop(reason), data}
    end
  end

  defp after_cas(data, from, reading, reply) do
    case drain(data) do
      {:ok, data} ->
        case engine(data) do
          {:off, _} ->
            stop_off(data, from, reading, reply)

          :running ->
            keep_running(data, from, reading, reply)
        end

      {:error, reason} ->
        {:stop, unwrap_stop(reason), data}
    end
  end

  defp keep_running(data, from, reading, reply) do
    with {:ok, now_ms} <- sample_clock(machine_id(data), data.clock),
         {:ok, data, gen} <- compile_deferred(data, now_ms) do
      actions = reply_actions(from, reading, reply, :running) ++ gen
      next_keep(data, actions)
    else
      {:error, reason} -> {:stop, unwrap_stop(reason), data}
    end
  end

  defp stop_off(data, from, reading, reply) do
    case from do
      nil ->
        {:stop, :normal, data}

      from ->
        {:stop_and_reply, :normal, reply_actions(from, reading, reply, engine(data)), data}
    end
  end

  defp sync_loop(data, from, fixed_now) do
    case drain(data) do
      {:ok, data} ->
        case engine(data) do
          {:off, _} ->
            {:stop_and_reply, :normal, [{:reply, from, :ok}], data}

          :running ->
            sync_running(data, from, fixed_now)
        end

      {:error, reason} ->
        {:stop, unwrap_stop(reason), data}
    end
  end

  defp sync_running(data, from, fixed_now) do
    case EffectProtocol.recovery_actions(data.base, fixed_now) do
      %{step: :deferred, actions: [{:deliver_expired, intent}]} ->
        sync_deliver(data, from, fixed_now, intent)

      %{step: :deferred, actions: [{:queue_next, intent}]} ->
        sync_deliver(data, from, fixed_now, intent)

      %{step: :deferred, actions: actions} ->
        {gen, armed} =
          Runtime.compile_arms(actions, data.armed, pending(data), clock: clock_kind(data.clock))

        {:keep_state, %{data | armed: armed}, [{:reply, from, :ok} | gen]}

      %{step: :done} ->
        {:stop_and_reply, :normal, [{:reply, from, :ok}], data}

      other ->
        raise ArgumentError,
              "Durable.Adapter sync_clock expected deferred or one due trigger, got: #{inspect(other)}"
    end
  end

  defp sync_deliver(data, from, fixed_now, %{id: effect_id, want: want} = _intent) do
    event = slot_event(want)
    cause = {:delivered, effect_id, event}
    id = machine_id(data)
    old = data.machine

    with {:ok, new_machine} <- guarded_turn(id, old, event),
         plan =
           EffectPlan.plan_turn(
             data.base,
             new_machine,
             plan_cause(cause),
             plan_ctx(fixed_now, data.delivery)
           ),
         {:ok, base} <- commit_ok(Transaction.commit_entry(data.store, plan)) do
      data = %{data | machine: new_machine, base: base}
      maybe_transition(old, new_machine, event)
      sync_loop(data, from, fixed_now)
    else
      {:error, reason} -> {:stop, unwrap_stop(reason), data}
    end
  end

  defp maybe_reading(nil, _id, _machine), do: {:ok, nil}

  defp maybe_reading(_from, id, machine) do
    guarded(id, :reading, fn -> Crank.reading(machine) end)
  end

  defp instantiate_machine(id, module, args) do
    case guarded(id, :instantiate, fn -> Crank.instantiate(module, args) end) do
      {:ok, {:ok, %Crank{} = machine}} ->
        {:ok, machine}

      {:ok, {:stop, reason}} ->
        {:error, {:crank_durable_start_stopped, id, reason}}

      {:ok, {:error, reason}} ->
        {:error, {:crank_durable_start_error, id, reason}}

      {:ok, other} ->
        {:error, {:crank_durable_callback_failure, id, :instantiate, :return, other}}

      {:error, _} = error ->
        error
    end
  end

  defp hydrate_machine(id, snapshot) do
    case guarded(id, :hydrate, fn -> Crank.resume(snapshot) end) do
      {:ok, %Crank{} = machine} ->
        {:ok, machine}

      {:ok, other} ->
        {:error, {:crank_durable_callback_failure, id, :hydrate, :return, other}}

      {:error, _} = error ->
        error
    end
  end

  defp guarded_turn(id, machine, event) do
    {:ok, Crank.turn(machine, event)}
  rescue
    e ->
      emit_exception(machine, event, :error, e, __STACKTRACE__)
      {:error, {:crank_durable_callback_failure, id, :turn, :error, e}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      emit_exception(machine, event, kind, reason, __STACKTRACE__)
      {:error, {:crank_durable_callback_failure, id, :turn, kind, reason}}
  end

  defp sample_clock(id, clock) do
    case guarded(id, :clock, fn -> Crank.Clock.unix_ms(clock) end) do
      {:ok, n} when is_integer(n) ->
        {:ok, n}

      {:ok, other} ->
        {:error, {:crank_durable_callback_failure, id, :clock, :return, other}}

      {:error, _} = error ->
        error
    end
  end

  defp guarded(id, phase, fun) do
    {:ok, fun.()}
  rescue
    e ->
      {:error, {:crank_durable_callback_failure, id, phase, :error, e}}
  catch
    kind, reason when kind in [:exit, :throw] ->
      {:error, {:crank_durable_callback_failure, id, phase, kind, reason}}
  end

  defp drain(%{store: store, base: base} = data) do
    case Transaction.drain_immediate(store, base, &dispatch/1) do
      {:ok, next} -> {:ok, %{data | base: next}}
      {:shutdown, reason} -> {:error, {:shutdown, reason}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp compile_deferred(data, now_ms) do
    case EffectProtocol.recovery_actions(data.base, now_ms) do
      %{step: :deferred, actions: actions} ->
        {gen, armed} =
          Runtime.compile_arms(actions, data.armed, pending(data), clock: clock_kind(data.clock))

        {:ok, %{data | armed: armed}, gen}

      %{step: :done} ->
        {:ok, data, []}

      other ->
        raise ArgumentError,
              "Durable.Adapter expected deferred or done after drain, got: #{inspect(other)}"
    end
  end

  defp dispatch(%{want: {:send, dest, message}}) do
    send(dest, message)
  end

  defp dispatch(%{want: {:telemetry, event, measurements, metadata}}) do
    :telemetry.execute(event, measurements, metadata)
  end

  defp dispatch(other) do
    raise ArgumentError, "Durable.Adapter dispatch is send or telemetry, got: #{inspect(other)}"
  end

  defp commit_ok({:ok, base}), do: {:ok, base}
  defp commit_ok({:shutdown, reason}), do: {:error, {:shutdown, reason}}
  defp commit_ok({:error, reason}), do: {:error, reason}

  defp unwrap_stop({:shutdown, reason}), do: {:shutdown, reason}
  defp unwrap_stop(reason), do: reason

  defp next_keep(%{machine: %{state: state}} = data, actions) do
    {:next_state, state, data, actions}
  end

  defp reply_actions(nil, _reading, _mode, _engine), do: []

  defp reply_actions(from, reading, :reading, _engine) do
    [{:reply, from, reading}]
  end

  defp reply_actions(from, reading, :with_engine, engine) do
    [{:reply, from, {reading, engine}}]
  end

  defp maybe_transition(old, new, event) do
    if new.visit_seq != old.visit_seq do
      emit(:transition, %{
        module: new.module,
        from: old.state,
        to: new.state,
        old_state: old.state,
        new_state: new.state,
        event: event,
        memory: new.memory,
        visit_seq: new.visit_seq
      })
    end
  end

  defp emit_exception(machine, event, kind, reason, stacktrace) do
    emit(:exception, %{
      module: machine.module,
      state: machine.state,
      event: event,
      memory: machine.memory,
      kind: kind,
      reason: reason,
      stacktrace: stacktrace
    })
  end

  defp emit(name, metadata) do
    :telemetry.execute([:crank, name], %{system_time: System.system_time()}, metadata)
  end

  defp plan_ctx(now_ms, delivery), do: %{now_ms: now_ms, delivery: delivery}
  defp plan_cause(:none), do: :none
  defp plan_cause({:delivered, id, event}), do: {:delivered, id, event}

  # Only Native arms OTP timers. Manual and custom `{module, state}` clocks
  # are virtual; `sync_clock` delivers due work from the sampled unix_ms.
  defp clock_kind({Crank.Clock.Native, _}), do: :native
  defp clock_kind(_clock), do: :manual

  defp machine_id(%{base: {id, _, _, _}}), do: id
  defp pending(%{base: {_, _, _, pending}}), do: pending
  defp engine(%{base: {_, _, %{engine: engine}, _}}), do: engine
  defp engine(%{machine: %Crank{engine: engine}}), do: engine

  defp slot_event({:after, _ms, event}), do: event
  defp slot_event({:after, _name, _ms, event}), do: event
  defp slot_event({:next, event}), do: event
end
