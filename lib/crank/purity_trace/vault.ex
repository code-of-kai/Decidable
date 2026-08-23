defmodule Crank.PurityTrace.Vault do
  @moduledoc false

  # This is deliberately a raw receive loop, not an OTP system process.
  # `:sys.get_state/2` and `:sys.replace_state/2` can execute arbitrary code
  # inside a GenServer. Keeping the trace-session value here means those
  # callbacks can see only an opaque process capability, never the strong
  # session handle or the private ETS table that contains it.

  alias Crank.Check.Blacklist

  @call_tag :crank_purity_trace_vault_call
  @reply_tag :crank_purity_trace_vault_reply
  @delivered_tag :crank_purity_trace_vault_delivered
  @call_progress_tag :crank_purity_trace_vault_call_progress
  @shutdown_progress_tag :crank_purity_trace_vault_shutdown_progress
  @ready_tag :crank_purity_trace_vault_ready
  @default_prefix_tracker :crank_default_prefix_tracker
  @required_target :crank_required_trace_target
  @start_timeout_ms 5_000
  @call_timeout_ms 5_000
  @shutdown_timeout_ms 5_000

  @type t :: %{pid: pid(), token: reference(), monitor: reference()}

  @doc false
  @spec start_link() :: {:ok, t()}
  def start_link do
    owner = self()
    token = make_ref()
    pid = spawn_link(fn -> init(owner, token) end)

    receive do
      {@ready_tag, ^pid, ^token} ->
        {:ok, %{pid: pid, token: token, monitor: Process.monitor(pid)}}
    after
      @start_timeout_ms ->
        Process.exit(pid, :kill)
        exit({:shutdown, :purity_trace_vault_start_timeout})
    end
  end

  @doc false
  @spec open(t(), reference(), pid(), [term()], pid(), reference()) ::
          :ok | {:failed, :owned | :unowned, {:raise, atom(), term(), list()}}
  def open(vault, op_ref, tracer, forbidden, worker, result_ref) do
    call(vault, {:open, op_ref, tracer, forbidden, worker, result_ref})
  end

  @doc false
  @spec replace(t(), reference(), pos_integer(), pid(), pid(), reference()) ::
          :ok | {:failed, {:raise, atom(), term(), list()}}
  def replace(vault, op_ref, generation, prev_worker, next_worker, result_ref) do
    call(vault, {:replace, op_ref, generation, prev_worker, next_worker, result_ref})
  end

  @doc false
  @spec begin_delivery(t(), reference(), pos_integer(), pid(), reference(), term()) ::
          {:ok, reference()} | {:error, atom()}
  def begin_delivery(vault, op_ref, generation, worker, result_ref, mode) do
    call(vault, {:begin_delivery, op_ref, generation, worker, result_ref, mode})
  end

  @doc false
  @spec confirm_manual_delivery(
          t(),
          reference(),
          pos_integer(),
          pid(),
          reference(),
          reference()
        ) ::
          :ok | {:error, atom()}
  def confirm_manual_delivery(vault, op_ref, generation, worker, result_ref, flush_ref) do
    call(
      vault,
      {:confirm_manual_delivery, op_ref, generation, worker, result_ref, flush_ref}
    )
  end

  @doc false
  @spec cancel_delivery(t(), reference()) :: :ok
  def cancel_delivery(vault, flush_ref) do
    call(vault, {:cancel_delivery, flush_ref})
  end

  @doc false
  @spec destroy(t(), reference()) :: :destroyed | :already_gone | :missing | :failed
  def destroy(vault, op_ref), do: call(vault, {:destroy, op_ref})

  @doc false
  @spec metadata(t()) :: map()
  def metadata(vault), do: call(vault, :metadata)

  @doc false
  @spec shutdown(t()) :: :ok
  def shutdown(%{pid: pid, token: token}) do
    if Process.alive?(pid) do
      ref = make_ref()
      shutdown_monitor = Process.monitor(pid)
      deadline = System.monotonic_time(:millisecond) + @shutdown_timeout_ms
      send(pid, {@call_tag, token, self(), ref, :shutdown})

      await_shutdown(pid, token, ref, shutdown_monitor, deadline)
    else
      :ok
    end
  end

  defp await_shutdown(pid, token, ref, monitor, deadline) do
    receive do
      {@reply_tag, ^pid, ^token, ^ref, :ok} ->
        await_shutdown_down(pid, monitor, shutdown_deadline())

      {@shutdown_progress_tag, ^pid, ^token, ^ref} ->
        await_shutdown(pid, token, ref, monitor, shutdown_deadline())

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :ok
    after
      remaining_ms(deadline) -> shutdown_timeout()
    end
  end

  defp await_shutdown_down(pid, monitor, deadline) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      remaining_ms(deadline) -> shutdown_timeout()
    end
  end

  defp remaining_ms(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp shutdown_deadline,
    do: System.monotonic_time(:millisecond) + @shutdown_timeout_ms

  defp shutdown_timeout, do: exit({:shutdown, :purity_trace_vault_shutdown_timeout})

  defp call(%{pid: pid, token: token, monitor: monitor}, request) do
    ref = make_ref()
    send(pid, {@call_tag, token, self(), ref, request})

    await_call(pid, token, ref, monitor, call_deadline())
  end

  defp await_call(pid, token, ref, monitor, deadline) do
    receive do
      {@reply_tag, ^pid, ^token, ^ref, reply} ->
        reply

      {@call_progress_tag, ^pid, ^token, ^ref} ->
        await_call(pid, token, ref, monitor, call_deadline())

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        exit({:shutdown, :purity_trace_vault_down})
    after
      remaining_ms(deadline) -> exit({:shutdown, :purity_trace_vault_call_timeout})
    end
  end

  defp call_deadline, do: System.monotonic_time(:millisecond) + @call_timeout_ms

  defp init(owner, token) do
    owner_mon = Process.monitor(owner)
    table = :ets.new(:crank_purity_trace_vault, [:set, :private, {:heir, :none}])
    send(owner, {@ready_tag, self(), token})

    loop(%{
      owner: owner,
      owner_mon: owner_mon,
      token: token,
      table: table,
      pending: %{}
    })
  end

  defp loop(state) do
    receive do
      {@call_tag, token, owner, request_ref, :shutdown}
      when token == state.token and owner == state.owner and is_reference(request_ref) ->
        destroy_all(state.table, fn ->
          send(owner, {@shutdown_progress_tag, self(), token, request_ref})
        end)

        send(owner, {@reply_tag, self(), token, request_ref, :ok})
        :ok

      {@call_tag, token, owner, request_ref, request}
      when token == state.token and owner == state.owner and is_reference(request_ref) ->
        progress = fn -> send(owner, {@call_progress_tag, self(), token, request_ref}) end
        {reply, next_state, :continue} = dispatch(request, state, progress)
        send(owner, {@reply_tag, self(), token, request_ref, reply})
        loop(next_state)

      {:trace_delivered, worker, flush_ref} ->
        loop(delivery_confirmed(state, worker, flush_ref))

      {:DOWN, owner_mon, :process, owner, _reason}
      when owner_mon == state.owner_mon and owner == state.owner ->
        destroy_all(state.table)
        :ok

      _unknown ->
        loop(state)
    end
  end

  defp dispatch({:open, op_ref, tracer, forbidden, worker, result_ref}, state, progress) do
    reply = open_session(state.table, op_ref, tracer, forbidden, worker, result_ref, progress)
    {reply, state, :continue}
  end

  defp dispatch(request, state, _progress), do: dispatch(request, state)

  defp dispatch(
         {:replace, op_ref, generation, prev_worker, next_worker, result_ref},
         state
       ) do
    reply =
      replace_session(
        state.table,
        op_ref,
        generation,
        prev_worker,
        next_worker,
        result_ref
      )

    {reply, state, :continue}
  end

  defp dispatch(
         {:begin_delivery, op_ref, generation, worker, result_ref, mode},
         state
       ) do
    case begin_session_delivery(
           state.table,
           op_ref,
           generation,
           worker,
           result_ref,
           mode
         ) do
      {:ok, flush_ref, :native} ->
        pending =
          Map.put(
            state.pending,
            flush_ref,
            {:native, op_ref, generation, worker, result_ref}
          )

        {{:ok, flush_ref}, %{state | pending: pending}, :continue}

      {:ok, flush_ref, :manual} ->
        pending =
          Map.put(
            state.pending,
            flush_ref,
            {:manual, op_ref, generation, worker, result_ref}
          )

        {{:ok, flush_ref}, %{state | pending: pending}, :continue}

      {:error, reason} ->
        {{:error, reason}, state, :continue}
    end
  end

  defp dispatch(
         {:confirm_manual_delivery, op_ref, generation, worker, result_ref, flush_ref},
         state
       ) do
    case Map.get(state.pending, flush_ref) do
      {:manual, ^op_ref, ^generation, ^worker, ^result_ref} ->
        reply = mark_retired(state.table, op_ref, generation, worker, result_ref)
        pending = Map.delete(state.pending, flush_ref)
        {reply, %{state | pending: pending}, :continue}

      _other ->
        {{:error, :stale_delivery}, state, :continue}
    end
  end

  defp dispatch({:cancel_delivery, flush_ref}, state) do
    {:ok, %{state | pending: Map.delete(state.pending, flush_ref)}, :continue}
  end

  defp dispatch({:destroy, op_ref}, state) do
    outcome = destroy_owned(state.table, op_ref)
    pending = drop_pending_op(state.pending, op_ref)
    {outcome, %{state | pending: pending}, :continue}
  end

  defp dispatch(:metadata, state) do
    metadata = %{
      pid: self(),
      owner: state.owner,
      named_table: :ets.info(state.table, :named_table),
      protection: :ets.info(state.table, :protection),
      heir: :ets.info(state.table, :heir),
      active_sessions: :ets.info(state.table, :size),
      pending_deliveries: map_size(state.pending)
    }

    {metadata, state, :continue}
  end

  defp dispatch(_unknown, state), do: {{:error, :invalid_request}, state, :continue}

  defp open_session(table, op_ref, tracer, forbidden, worker, result_ref, progress) do
    case :ets.lookup(table, op_ref) do
      [] ->
        create_and_attach(table, op_ref, tracer, forbidden, worker, result_ref, progress)

      [_existing] ->
        {:failed, :owned, protocol_raise(:open, 6, "trace session is already open")}
    end
  end

  defp create_and_attach(table, op_ref, tracer, forbidden, worker, result_ref, progress) do
    case create_session(tracer) do
      {:ok, session} ->
        store_and_attach(
          table,
          op_ref,
          tracer,
          forbidden,
          worker,
          result_ref,
          session,
          progress
        )

      {:failed, failure} ->
        {:failed, :unowned, failure}
    end
  end

  defp create_session(tracer) do
    {:ok, :trace.session_create(:crank_purity_trace, tracer, [])}
  catch
    kind, reason -> {:failed, sanitized_raise(kind, reason, __STACKTRACE__)}
  end

  defp store_and_attach(
         table,
         op_ref,
         tracer,
         forbidden,
         worker,
         result_ref,
         session,
         progress
       ) do
    row = %{
      session: session,
      tracer: tracer,
      trace_send: traces_send?(forbidden),
      generation: 1,
      worker: worker,
      result_ref: result_ref,
      retired?: false
    }

    true = :ets.insert(table, {op_ref, row})
    progress.()
    arm_protocol_patterns(session)
    progress.()

    Enum.each(forbidden, fn target ->
      target
      |> arm_pattern(session)
      |> validate_arm_result!(target, target_policy(target, forbidden))

      progress.()
    end)

    maybe_arm_default_prefix_tracker(session, forbidden)
    progress.()

    maybe_arm_result_send(session, tracer, worker, result_ref, row.trace_send)

    1 =
      :trace.process(session, worker, true, [
        :call,
        :return_to,
        :arity,
        :garbage_collection
      ])

    :ok
  catch
    kind, reason ->
      ownership = if :ets.member(table, op_ref), do: :owned, else: :unowned

      if ownership == :unowned do
        _ = destroy_session(session)
      end

      {:failed, ownership, sanitized_raise(kind, reason, __STACKTRACE__, session)}
  end

  defp replace_session(table, op_ref, generation, prev_worker, next_worker, result_ref) do
    case :ets.lookup(table, op_ref) do
      [
        {^op_ref,
         %{
           generation: ^generation,
           worker: ^prev_worker,
           retired?: true
         } = row}
      ] ->
        attach_replacement(table, op_ref, row, next_worker, result_ref)

      [{^op_ref, %{generation: ^generation, worker: ^prev_worker}}] ->
        {:failed, protocol_raise(:replace, 6, "previous generation is not retired")}

      [{^op_ref, _row}] ->
        {:failed, protocol_raise(:replace, 6, "stale trace generation")}

      [] ->
        {:failed, protocol_raise(:replace, 6, "trace session is missing")}
    end
  end

  defp attach_replacement(table, op_ref, row, next_worker, result_ref) do
    maybe_arm_result_send(row.session, row.tracer, next_worker, result_ref, row.trace_send)

    1 =
      :trace.process(row.session, next_worker, true, [
        :call,
        :return_to,
        :arity,
        :garbage_collection
      ])

    next = %{
      row
      | generation: row.generation + 1,
        worker: next_worker,
        result_ref: result_ref,
        retired?: false
    }

    true = :ets.insert(table, {op_ref, next})
    :ok
  catch
    kind, reason ->
      {:failed, sanitized_raise(kind, reason, __STACKTRACE__, row.session)}
  end

  defp begin_session_delivery(table, op_ref, generation, worker, result_ref, mode) do
    case :ets.lookup(table, op_ref) do
      [
        {^op_ref,
         %{
           session: session,
           generation: ^generation,
           worker: ^worker,
           result_ref: ^result_ref,
           retired?: false
         }}
      ] ->
        delivered_reference(mode, session, worker)

      [{^op_ref, %{retired?: true}}] ->
        {:error, :already_attested}

      [{^op_ref, _row}] ->
        {:error, :stale_generation}

      [] ->
        {:error, :session_vault_missing}
    end
  end

  defp delivered_reference(:native, session, worker) do
    case :trace.delivered(session, worker) do
      flush_ref when is_reference(flush_ref) -> {:ok, flush_ref, :native}
      _other -> {:error, :trace_delivery_failed}
    end
  catch
    _kind, _reason -> {:error, :trace_delivery_failed}
  end

  defp delivered_reference(:manual, _session, _worker),
    do: {:ok, make_ref(), :manual}

  defp delivered_reference({:manual, flush_ref}, _session, _worker)
       when is_reference(flush_ref),
       do: {:ok, flush_ref, :manual}

  defp delivered_reference(:fail, _session, _worker), do: {:error, :trace_delivery_failed}
  defp delivered_reference(_mode, _session, _worker), do: {:error, :invalid_delivery_mode}

  defp delivery_confirmed(state, worker, flush_ref) do
    case Map.get(state.pending, flush_ref) do
      {:native, op_ref, generation, ^worker, result_ref} ->
        case mark_retired(state.table, op_ref, generation, worker, result_ref) do
          :ok ->
            send(
              state.owner,
              {@delivered_tag, self(), state.token, op_ref, generation, worker, result_ref,
               flush_ref}
            )

          {:error, _reason} ->
            :ok
        end

        %{state | pending: Map.delete(state.pending, flush_ref)}

      _other ->
        state
    end
  end

  defp mark_retired(table, op_ref, generation, worker, result_ref) do
    case :ets.lookup(table, op_ref) do
      [
        {^op_ref,
         %{
           generation: ^generation,
           worker: ^worker,
           result_ref: ^result_ref,
           retired?: false
         } = row}
      ] ->
        true = :ets.insert(table, {op_ref, %{row | retired?: true}})
        :ok

      [
        {^op_ref,
         %{
           generation: ^generation,
           worker: ^worker,
           result_ref: ^result_ref,
           retired?: true
         }}
      ] ->
        :ok

      [{^op_ref, _row}] ->
        {:error, :stale_generation}

      [] ->
        {:error, :session_vault_missing}
    end
  end

  defp destroy_owned(table, op_ref) do
    case :ets.lookup(table, op_ref) do
      [{^op_ref, %{session: session}}] ->
        case destroy_session(session) do
          :failed ->
            :failed

          true ->
            true = :ets.delete(table, op_ref)
            :destroyed

          false ->
            true = :ets.delete(table, op_ref)
            :already_gone
        end

      [] ->
        :missing
    end
  end

  defp destroy_all(table), do: destroy_all(table, fn -> :ok end)

  defp destroy_all(table, progress) do
    table
    |> :ets.tab2list()
    |> Enum.each(fn {_op_ref, %{session: session}} ->
      _ = destroy_session(session)
      progress.()
    end)

    :ets.delete_all_objects(table)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp destroy_session(session) do
    case :trace.session_destroy(session) do
      true -> true
      false -> false
      _other -> :failed
    end
  catch
    _kind, _reason -> :failed
  end

  defp drop_pending_op(pending, op_ref) do
    Map.reject(pending, fn
      {_flush_ref, {_mode, pending_op, _generation, _worker, _result_ref}} ->
        pending_op == op_ref
    end)
  end

  defp protocol_raise(function, arity, message) do
    {:raise, :error, %ArgumentError{message: message},
     [
       {__MODULE__, function, arity, [file: __ENV__.file, line: __ENV__.line]}
     ]}
  end

  defp sanitized_raise(kind, reason, stack, session \\ nil) do
    {:raise, kind, safe_term(reason, session), Enum.map(stack, &sanitize_frame(&1, session))}
  end

  defp sanitize_frame({module, function, args, meta}, session) do
    {module, function, frame_arity(args), safe_meta(meta, session)}
  end

  defp sanitize_frame({module, function, args}, _session) do
    {module, function, frame_arity(args)}
  end

  defp sanitize_frame(other, session), do: safe_term(other, session)

  defp frame_arity(args) when is_list(args), do: length(args)
  defp frame_arity(arity) when is_integer(arity), do: arity
  defp frame_arity(_args), do: :unknown

  defp safe_meta(meta, session) when is_list(meta) do
    meta
    |> Keyword.take([:file, :line])
    |> safe_term(session)
  end

  defp safe_meta(_meta, _session), do: []

  defp safe_term(term, session) when session != nil and term === session,
    do: :redacted_trace_session

  defp safe_term({ref, {:crank_purity_trace, _id}}, _session) when is_reference(ref),
    do: :redacted_trace_session

  defp safe_term(tuple, session) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.map(&safe_term(&1, session))
    |> List.to_tuple()
  end

  defp safe_term([], _session), do: []

  defp safe_term([head | tail], session),
    do: [safe_term(head, session) | safe_term(tail, session)]

  defp safe_term(map, session) when is_map(map) do
    map
    |> Map.to_list()
    |> Map.new(fn {key, value} ->
      {safe_term(key, session), safe_term(value, session)}
    end)
  end

  defp safe_term(other, _session), do: other

  defp arm_pattern({@default_prefix_tracker, token}, _session) when is_reference(token), do: :ok

  defp arm_pattern({@required_target, target}, session), do: arm_pattern(target, session)

  defp arm_pattern(:persistent_term, session) do
    :trace.function(session, {:persistent_term, :_, :_}, true, [:local])
  end

  defp arm_pattern({:persistent_term, function, arity}, session)
       when is_atom(function) do
    :trace.function(session, {:persistent_term, function, arity}, true, [:local])
  end

  defp arm_pattern({:erlang, :whereis, arity}, session) do
    :trace.function(session, {:erlang, :whereis, arity}, true, [:local])
  end

  defp arm_pattern({:erlang, function, arity}, session)
       when function in [:monitor, :demonitor] do
    # Local tracing emits :return_to, allowing Session to distinguish a
    # callback-owned process effect from code_server's cold-load bookkeeping.
    :trace.function(session, {:erlang, function, arity}, true, [:local])
  end

  defp arm_pattern(mod, session) when is_atom(mod) do
    :trace.function(session, {mod, :_, :_}, true, [])
  end

  defp arm_pattern({module, function, arity}, session)
       when is_atom(module) and is_atom(function) do
    :trace.function(session, {module, function, arity}, true, [])
  end

  defp validate_arm_result!(0, target, :custom) do
    raise ArgumentError,
          "forbidden trace target #{inspect(display_target(target))} matched no runtime-observable function"
  end

  defp validate_arm_result!(0, target, :default) do
    if target_module_loaded?(target) do
      raise ArgumentError,
            "default forbidden trace target #{inspect(target)} is loaded but matched no runtime-observable function"
    end

    :ok
  end

  defp validate_arm_result!(count, _target, _target_policy)
       when is_integer(count) and count >= 0,
       do: :ok

  defp validate_arm_result!(:ok, {@default_prefix_tracker, token}, :default)
       when is_reference(token),
       do: :ok

  defp target_module_loaded?(module) when is_atom(module),
    do: :erlang.module_loaded(module)

  defp target_module_loaded?({module, _function, _arity}) when is_atom(module),
    do: :erlang.module_loaded(module)

  defp target_policy({@required_target, _target}, _forbidden), do: :custom

  defp target_policy(_target, forbidden) do
    if prefix_tracker(forbidden), do: :default, else: :custom
  end

  defp display_target({@required_target, target}), do: target
  defp display_target(target), do: target

  defp arm_protocol_patterns(session) do
    1 = :trace.function(session, {:erlang, :process_flag, 2}, true, [])
  end

  defp maybe_arm_default_prefix_tracker(session, forbidden) do
    case prefix_tracker(forbidden) do
      nil ->
        :ok

      token ->
        0 = :trace.function(session, :on_load, [{:_, [], [{:message, token}]}], [])

        Enum.each(Blacklist.loaded_runtime_prefix_targets(), fn module ->
          arm_pattern(module, session)
        end)
    end

    :ok
  end

  defp prefix_tracker(forbidden) do
    Enum.find_value(forbidden, fn
      {@default_prefix_tracker, token} when is_reference(token) -> token
      _other -> nil
    end)
  end

  defp traces_send?(forbidden) do
    Enum.any?(forbidden, fn
      {@required_target, target} -> traces_send?([target])
      :erlang -> true
      {:erlang, function, arity} -> function in [:send, :_] and arity in [2, :_]
      _other -> false
    end)
  end

  defp maybe_arm_result_send(session, tracer, worker, result_ref, true)
       when is_reference(result_ref) do
    match_spec = [
      {
        [
          tracer,
          {:crank_trace_result, result_ref, worker, :_, :_, :_, :_, :_, :_, :_}
        ],
        [],
        [{:message, false}]
      },
      {[:_, :_], [], []}
    ]

    1 = :trace.function(session, {:erlang, :send, 2}, match_spec, [])
  end

  defp maybe_arm_result_send(_session, _tracer, _worker, _result_ref, _trace_send), do: :ok
end
