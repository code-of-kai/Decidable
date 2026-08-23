defmodule Crank.PurityTrace.Session do
  @moduledoc false

  # Private extract of the PurityTrace engine. Public facade delegates
  # `trace_pure/2` here. `trace/2` and the first nonempty sequence worker share
  # one Coordinator round-trip: create + arm + attach. Later sequence workers
  # attach separately. Step results are strictly `{:cont, next} | {:halt, payload}`.
  # The parent prefix includes the initial machine, matching PropertyTest acc-before.

  alias Crank.Check.Blacklist
  alias Crank.Errors
  alias Crank.PurityTrace
  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.Guardian

  @default_timeout 1_000
  @default_max_heap_size_bytes 10_000_000
  @flush_timeout_ms 5_000
  @guardian_join_timeout_ms 5_000
  @default_prefix_tracker :crank_default_prefix_tracker
  @required_target :crank_required_trace_target
  @unobservable_exact_targets [
    {:erlang, :get, 1},
    {:erlang, :apply, 2},
    {:erlang, :apply, 3},
    {Kernel, :apply, 2},
    {Kernel, :apply, 3}
  ]

  @spec trace((-> term()), keyword()) :: Crank.PurityTrace.result()
  def trace(fun, opts) when is_function(fun, 0) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_heap_bytes = Keyword.get(opts, :max_heap_size, @default_max_heap_size_bytes)
    forbidden = forbidden_targets(opts)
    allow = opts |> Keyword.get(:allow, []) |> normalize_allow!()
    check_atom_table = Keyword.get(opts, :atom_table_check, false)

    emit_allow_telemetry(allow)

    parent = self()
    heap_words = div(max_heap_bytes, :erlang.system_info(:wordsize))

    Enum.each(forbidden, &preload_target/1)
    coordinator = required_coordinator!()
    {guardian, op_ref} = start_guardian!(parent, coordinator)
    gmon = Process.monitor(guardian)

    try do
      {worker, gen, result_ref} =
        Guardian.setup(guardian, parent, forbidden, fun, heap_words, check_atom_table)

      collect_attached(worker, %{
        coordinator: coordinator,
        op_ref: op_ref,
        timeout: timeout,
        allow: allow,
        check_atom_table: check_atom_table,
        guardian: guardian,
        gen: gen,
        result_ref: result_ref,
        gmon: gmon,
        default_prefix_tracker: prefix_tracker(forbidden)
      })
    after
      barrier_close(coordinator, op_ref, guardian, gmon)
    end
  end

  @type sequence_step :: (term(), term() -> {:cont, term()} | {:halt, term()})

  @spec trace_sequence(term(), [term()], sequence_step(), keyword()) ::
          {:ok, term(), [term()]}
          | {:halt, term(), [term()], [PurityTrace.trace_event()], term()}
          | {:impurity, [Crank.Errors.Violation.t()], [term()], [PurityTrace.trace_event()],
             term()}
          | {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, [term()],
             [PurityTrace.trace_event()], term()}
  def trace_sequence(initial, [], step, _opts) when is_function(step, 2) do
    {:ok, initial, [initial]}
  end

  def trace_sequence(initial, events, step, opts)
      when is_list(events) and is_function(step, 2) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_heap_bytes = Keyword.get(opts, :max_heap_size, @default_max_heap_size_bytes)
    forbidden = forbidden_targets(opts)
    allow = opts |> Keyword.get(:allow, []) |> normalize_allow!()
    check_atom_table = Keyword.get(opts, :atom_table_check, false)

    parent = self()
    heap_words = div(max_heap_bytes, :erlang.system_info(:wordsize))
    [first | rest] = events

    Enum.each(forbidden, &preload_target/1)
    emit_allow_telemetry(allow)
    coordinator = required_coordinator!()
    {guardian, op_ref} = start_guardian!(parent, coordinator)
    gmon = Process.monitor(guardian)

    try do
      {first_worker, gen, result_ref} =
        Guardian.setup(
          guardian,
          parent,
          forbidden,
          close_current(step, initial, first),
          heap_words,
          check_atom_table
        )

      scan_from_attached(first, rest, initial, %{
        first_worker: first_worker,
        gen: gen,
        result_ref: result_ref,
        step: step,
        coordinator: coordinator,
        op_ref: op_ref,
        heap_words: heap_words,
        check_atom_table: check_atom_table,
        timeout: timeout,
        allow: allow,
        guardian: guardian,
        gmon: gmon,
        default_prefix_tracker: prefix_tracker(forbidden)
      })
    after
      barrier_close(coordinator, op_ref, guardian, gmon)
    end
  end

  # ── Worker process ────────────────────────────────────────────────────────

  defp close_current(step, current, event) do
    fn -> step.(current, event) end
  end

  # The Coordinator is started on first use rather than booted with the
  # application — see `Crank.PurityTrace.Coordinator.ensure_started/0` and the
  # "What is deliberately not started" section of `Crank.Application`.
  defp required_coordinator! do
    case Coordinator.ensure_started() do
      {:ok, pid} ->
        pid

      {:error, :crank_not_started} ->
        raise ArgumentError,
              "the :crank application is not started, so PurityTrace cannot run. " <>
                "Add :crank to your application list, or call " <>
                "Application.ensure_all_started(:crank) first."

      {:error, reason} ->
        raise ArgumentError,
              "the PurityTrace Coordinator could not be started: #{inspect(reason)}"
    end
  end

  defp start_guardian!(caller, coordinator) do
    case Guardian.start(caller, coordinator) do
      {:ok, guardian, op_ref} ->
        {guardian, op_ref}

      {:error, :coordinator_missing} ->
        exit({:guardian_down, {:shutdown, :coordinator_down}})

      {:error, reason} ->
        raise ArgumentError, "PurityTrace Guardian failed to start: #{inspect(reason)}"
    end
  end

  defp barrier_close(coordinator, op_ref, guardian, gmon) do
    case committed_close(coordinator, op_ref, guardian) do
      :ok ->
        join_committed(guardian, gmon)
        :ok

      {:error, :session_already_gone} ->
        join_committed(guardian, gmon)
        raise ArgumentError, "Coordinator.close found session already gone"

      {:error, other} ->
        join_committed(guardian, gmon)
        raise ArgumentError, "Coordinator.close failed: #{inspect(other)}"

      {:unavailable, reason} ->
        await_failed_close(guardian, gmon, reason)
    end
  end

  defp committed_close(coordinator, op_ref, guardian) do
    Coordinator.close(coordinator, op_ref, guardian)
  catch
    :exit, reason ->
      {:unavailable, reason}
  end

  defp join_committed(guardian, gmon) do
    {reason, forced?} = stop_and_join_committed(guardian, gmon)

    case {reason, forced?} do
      {:killed, _forced?} ->
        # A DOWN reason has no sender provenance. Even after this process sends
        # :kill, an external killer can win the race, so accepting :killed as
        # self-owned would be a false clean. Cleanup is complete, but the trace
        # verdict must fail closed.
        exit(:killed)

      {{:shutdown, :coordinator_down}, _forced?} ->
        :ok

      {reason, _forced?} when reason in [:normal, :shutdown] ->
        :ok

      {reason, _forced?} ->
        exit({:guardian_down, reason})
    end
  end

  defp stop_and_join_committed(guardian, gmon) do
    stop_outcome =
      if Process.alive?(guardian) do
        try do
          :ok = GenServer.stop(guardian, :normal, @guardian_join_timeout_ms)
          :stopped
        catch
          :exit, reason -> {:stop_exit, reason}
        end
      else
        :already_down
      end

    case receive_guardian_down(guardian, gmon, 0) do
      {:down, reason} ->
        {reason, false}

      :timeout when stop_outcome == :stopped ->
        {await_guardian_down!(guardian, gmon, :stopped), false}

      :timeout ->
        force_and_join_guardian(guardian, gmon)
    end
  end

  defp force_and_join_guardian(guardian, gmon) do
    if Process.alive?(guardian) do
      Process.exit(guardian, :kill)
      {await_guardian_down!(guardian, gmon, :forced), true}
    else
      {await_guardian_down!(guardian, gmon, :already_down), false}
    end
  end

  defp await_guardian_down!(guardian, gmon, phase) do
    case receive_guardian_down(guardian, gmon, @guardian_join_timeout_ms) do
      {:down, reason} -> reason
      :timeout -> exit({:guardian_join_timeout, phase})
    end
  end

  defp receive_guardian_down(guardian, gmon, timeout) do
    receive do
      {:DOWN, ^gmon, :process, ^guardian, reason} -> {:down, reason}
    after
      timeout -> :timeout
    end
  end

  defp await_failed_close(guardian, gmon, original) do
    {reason, _forced?} =
      case receive_guardian_down(guardian, gmon, @guardian_join_timeout_ms) do
        {:down, reason} -> {reason, false}
        :timeout -> force_and_join_guardian(guardian, gmon)
      end

    case reason do
      {:shutdown, :coordinator_down} ->
        exit({:guardian_down, {:shutdown, :coordinator_down}})

      _reason ->
        exit({:close_failed, original})
    end
  end

  defp scan_from_attached(first_event, rest, initial, ctx) do
    case decide_step(collect_attached(ctx.first_worker, ctx), first_event, [initial]) do
      {:continue, current, acc} -> reduce_rest(rest, current, acc, ctx)
      other -> other
    end
  end

  defp reduce_rest(rest, current, acc, ctx) do
    case Enum.reduce_while(rest, {:scan, current, acc}, &scan_event(&1, &2, ctx)) do
      {:scan, last, acc} -> {:ok, last, Enum.reverse(acc)}
      other -> other
    end
  end

  defp scan_event(event, {:scan, current, acc}, ctx) do
    emit_allow_telemetry(ctx.allow)

    case run_step(current, event, acc, ctx) do
      {:continue, next, new_acc} -> {:cont, {:scan, next, new_acc}}
      other -> {:halt, other}
    end
  end

  defp run_step(current, event, acc, ctx) do
    case Guardian.replace(
           ctx.guardian,
           close_current(ctx.step, current, event),
           ctx.heap_words,
           ctx.check_atom_table
         ) do
      {worker, gen, result_ref}
      when is_pid(worker) and is_integer(gen) and is_reference(result_ref) ->
        decide_step(
          collect_attached(worker, %{ctx | gen: gen, result_ref: result_ref}),
          event,
          acc
        )

      other ->
        raise ArgumentError, "Guardian.replace failed: #{inspect(other)}"
    end
  end

  defp decide_step({:ok, step_result, trace}, event, acc) do
    case step_decision(step_result) do
      {:continue, next} -> {:continue, next, [next | acc]}
      {:stop, payload} -> {:halt, payload, Enum.reverse(acc), trace, event}
    end
  end

  defp decide_step({:impurity, vs, trace}, event, acc) do
    {:impurity, vs, Enum.reverse(acc), trace, event}
  end

  defp decide_step({:resource_exhausted, kind, trace}, event, acc) do
    {:resource_exhausted, kind, Enum.reverse(acc), trace, event}
  end

  defp step_decision({:cont, next}), do: {:continue, next}
  defp step_decision({:halt, payload}), do: {:stop, payload}

  defp step_decision(other) do
    raise ArgumentError,
          "Crank.PurityTrace.Session.trace_sequence/4 step must return {:cont, next} or {:halt, payload}, got: #{inspect(other)}"
  end

  defp collect_attached(worker, ctx) do
    monitor_ref = Process.monitor(worker)

    try do
      start_worker_deadline!(worker, ctx)
      collect_loop(worker, monitor_ref, ctx, [], :no_result, false)
    after
      Process.demonitor(monitor_ref, [:flush])
    end
  end

  defp start_worker_deadline!(worker, ctx) do
    case Guardian.start_current(
           ctx.guardian,
           ctx.gen,
           worker,
           ctx.result_ref,
           ctx.timeout
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        raise ArgumentError, "Guardian.start_current rejected: #{inspect(reason)}"
    end
  end

  # ── Pattern setup ─────────────────────────────────────────────────────────

  defp forbidden_targets(opts) do
    case {Keyword.fetch(opts, :forbidden_modules),
          Keyword.fetch(opts, :additional_forbidden_modules)} do
      {{:ok, _targets}, {:ok, _additional}} ->
        raise ArgumentError,
              ":forbidden_modules and :additional_forbidden_modules are mutually exclusive"

      {{:ok, targets}, :error} when is_list(targets) ->
        targets
        |> Enum.map(&normalize_forbidden_target!/1)
        |> Enum.uniq()

      {{:ok, invalid}, :error} ->
        raise ArgumentError,
              ":forbidden_modules must be a list of modules or MFA tuples, got: #{inspect(invalid)}"

      {:error, {:ok, additional}} when is_list(additional) ->
        default_targets(additional)

      {:error, {:ok, invalid}} ->
        raise ArgumentError,
              ":additional_forbidden_modules must be a list of modules or MFA tuples, got: #{inspect(invalid)}"

      {:error, :error} ->
        default_targets([])
    end
  end

  defp default_targets(additional) do
    defaults =
      PurityTrace.default_forbidden_targets()
      |> Enum.map(&normalize_forbidden_target!/1)
      |> Enum.uniq()

    required =
      additional
      |> Enum.map(&normalize_forbidden_target!/1)
      |> Enum.uniq()
      |> Enum.reject(&(&1 in defaults))
      |> Enum.map(&{@required_target, &1})

    [{@default_prefix_tracker, make_ref()} | defaults ++ required]
  end

  defp normalize_forbidden_target!({System, :os_time, arity}) do
    normalize_forbidden_target!({:os, :system_time, arity})
  end

  defp normalize_forbidden_target!({System, function, arity})
       when function in [:system_time, :monotonic_time, :unique_integer, :time_offset] do
    normalize_forbidden_target!({:erlang, function, arity})
  end

  defp normalize_forbidden_target!({Kernel, :make_ref, arity}),
    do: normalize_forbidden_target!({:erlang, :make_ref, arity})

  defp normalize_forbidden_target!({Kernel, :send, arity}),
    do: normalize_forbidden_target!({:erlang, :send, arity})

  defp normalize_forbidden_target!({Kernel, :spawn, arity}) when arity in [1, 3],
    do: normalize_forbidden_target!({:erlang, :spawn, arity})

  defp normalize_forbidden_target!({Kernel, :spawn_monitor, 1}),
    do: normalize_forbidden_target!({:erlang, :spawn_monitor, 1})

  defp normalize_forbidden_target!({Kernel, :spawn_monitor, 3}),
    do: normalize_forbidden_target!({:erlang, :spawn_monitor, 3})

  defp normalize_forbidden_target!({Kernel, :spawn_link, arity}) when arity in [1, 3],
    do: normalize_forbidden_target!({:erlang, :spawn_link, arity})

  defp normalize_forbidden_target!({Kernel, :exit, 1}),
    do: normalize_forbidden_target!({:erlang, :exit, 1})

  defp normalize_forbidden_target!({Kernel, :throw, 1}),
    do: normalize_forbidden_target!({:erlang, :throw, 1})

  # These Node functions remain observable wrapper calls. Keep their public
  # identity instead of normalizing them to guard BIFs that do not emit the
  # same call event.
  defp normalize_forbidden_target!({Node, function, arity} = target)
       when {function, arity} in [
              {:alive?, 0},
              {:self, 0},
              {:get_cookie, 0},
              {:set_cookie, 1},
              {:set_cookie, 2},
              {:monitor, 2},
              {:monitor, 3}
            ],
       do: target

  defp normalize_forbidden_target!({Node, :list, arity}) when arity in [0, 1],
    do: normalize_forbidden_target!({:erlang, :nodes, arity})

  defp normalize_forbidden_target!({Node, :list, :_}),
    do: normalize_forbidden_target!({:erlang, :nodes, :_})

  defp normalize_forbidden_target!({Node, :disconnect, 1}),
    do: normalize_forbidden_target!({:erlang, :disconnect_node, 1})

  defp normalize_forbidden_target!({Node, :spawn, 2}),
    do: normalize_forbidden_target!({:erlang, :spawn, 2})

  defp normalize_forbidden_target!({Node, :spawn, 3}),
    do: normalize_forbidden_target!({:erlang, :spawn_opt, 3})

  defp normalize_forbidden_target!({Node, :spawn, 4}),
    do: normalize_forbidden_target!({:erlang, :spawn, 4})

  defp normalize_forbidden_target!({Node, :spawn, 5}),
    do: normalize_forbidden_target!({:erlang, :spawn_opt, 5})

  defp normalize_forbidden_target!({Node, :spawn, :_} = target),
    do: reject_ambiguous_target!(target, [2, 3, 4, 5])

  defp normalize_forbidden_target!({Node, :spawn_link, arity}) when arity in [2, 4],
    do: normalize_forbidden_target!({:erlang, :spawn_link, arity})

  defp normalize_forbidden_target!({Node, :spawn_monitor, arity}) when arity in [2, 4],
    do: normalize_forbidden_target!({:erlang, :spawn_monitor, arity})

  defp normalize_forbidden_target!({Port, :close, 1}),
    do: normalize_forbidden_target!({:erlang, :port_close, 1})

  defp normalize_forbidden_target!({Port, :command, arity}) when arity in [2, 3],
    do: normalize_forbidden_target!({:erlang, :port_command, arity})

  defp normalize_forbidden_target!({Port, :connect, 2}),
    do: normalize_forbidden_target!({:erlang, :port_connect, 2})

  defp normalize_forbidden_target!({Port, :info, arity}) when arity in [1, 2],
    do: normalize_forbidden_target!({:erlang, :port_info, arity})

  defp normalize_forbidden_target!({Port, :list, 0}),
    do: normalize_forbidden_target!({:erlang, :ports, 0})

  defp normalize_forbidden_target!({Port, :monitor, 1}),
    do: normalize_forbidden_target!({:erlang, :monitor, 2})

  defp normalize_forbidden_target!({Port, :demonitor, arity}) when arity in [1, 2],
    do: normalize_forbidden_target!({:erlang, :demonitor, arity})

  defp normalize_forbidden_target!({Port, :open, 2}),
    do: normalize_forbidden_target!({:erlang, :open_port, 2})

  defp normalize_forbidden_target!({Process, :get, 0}),
    do: normalize_forbidden_target!({:erlang, :get, 0})

  defp normalize_forbidden_target!({Process, :get, :_} = target),
    do: reject_ambiguous_target!(target, [0, 1, 2])

  defp normalize_forbidden_target!({Process, :alive?, arity}),
    do: normalize_forbidden_target!({:erlang, :is_process_alive, arity})

  defp normalize_forbidden_target!({Process, :list, arity}),
    do: normalize_forbidden_target!({:erlang, :processes, arity})

  defp normalize_forbidden_target!({Process, :registered, arity}),
    do: normalize_forbidden_target!({:erlang, :registered, arity})

  defp normalize_forbidden_target!({Process, :whereis, arity}),
    do: normalize_forbidden_target!({:erlang, :whereis, arity})

  defp normalize_forbidden_target!({Process, :register, arity}),
    do: normalize_forbidden_target!({:erlang, :register, arity})

  defp normalize_forbidden_target!({Process, :unregister, arity}),
    do: normalize_forbidden_target!({:erlang, :unregister, arity})

  # Trace the public wrapper rather than raw process_info. Rescue, throw, and
  # caught-exit bookkeeping can call raw process_info/2, so normalizing this
  # alias would misclassify deterministic callback control flow. Callers can
  # still request the raw Erlang MFA explicitly when that high-noise scope is
  # intentional.
  defp normalize_forbidden_target!({Process, :info, arity} = target)
       when arity in [1, 2, :_],
       do: target

  defp normalize_forbidden_target!({Process, :group_leader, arity}),
    do: normalize_forbidden_target!({:erlang, :group_leader, arity})

  defp normalize_forbidden_target!({Process, :flag, arity}),
    do: normalize_forbidden_target!({:erlang, :process_flag, arity})

  defp normalize_forbidden_target!({Process, :get_keys, arity}),
    do: normalize_forbidden_target!({:erlang, :get_keys, arity})

  defp normalize_forbidden_target!({Process, :put, arity}),
    do: normalize_forbidden_target!({:erlang, :put, arity})

  defp normalize_forbidden_target!({Process, :delete, arity}),
    do: normalize_forbidden_target!({:erlang, :erase, arity})

  defp normalize_forbidden_target!({Process, function, arity})
       when function in [
              :read_timer,
              :cancel_timer,
              :link,
              :unlink,
              :send,
              :send_after,
              :exit,
              :alias,
              :unalias
            ],
       do: normalize_forbidden_target!({:erlang, function, arity})

  defp normalize_forbidden_target!({Process, :monitor, 1}),
    do: normalize_forbidden_target!({:erlang, :monitor, 2})

  defp normalize_forbidden_target!({Process, :monitor, 2}),
    do: normalize_forbidden_target!({:erlang, :monitor, 3})

  defp normalize_forbidden_target!({Process, :monitor, :_} = target),
    do: reject_ambiguous_target!(target, [1, 2])

  defp normalize_forbidden_target!({Process, :demonitor, arity}) when arity in [1, 2],
    do: normalize_forbidden_target!({:erlang, :demonitor, arity})

  defp normalize_forbidden_target!({Process, :spawn, 2}),
    do: normalize_forbidden_target!({:erlang, :spawn_opt, 2})

  defp normalize_forbidden_target!({Process, :spawn, 4}),
    do: normalize_forbidden_target!({:erlang, :spawn_opt, 4})

  defp normalize_forbidden_target!({Process, :spawn, :_} = target),
    do: reject_ambiguous_target!(target, [2, 4])

  defp normalize_forbidden_target!(target) when target in @unobservable_exact_targets do
    reject_unobservable_target!(target)
  end

  defp normalize_forbidden_target!({module, function, arity} = target)
       when module in [Kernel, :erlang] and is_atom(function) and is_integer(arity) and arity >= 0 do
    if :erl_internal.guard_bif(function, arity) do
      reject_unobservable_target!(target)
    else
      target
    end
  end

  defp normalize_forbidden_target!(module) when is_atom(module), do: module

  defp normalize_forbidden_target!({module, function, arity} = target)
       when is_atom(module) and is_atom(function) and
              (arity == :_ or (is_integer(arity) and arity >= 0)),
       do: target

  defp normalize_forbidden_target!(invalid) do
    raise ArgumentError,
          "invalid forbidden trace target #{inspect(invalid)}; expected a module or {module, function, arity | :_}"
  end

  defp reject_unobservable_target!(target) do
    raise ArgumentError,
          "forbidden trace target #{inspect(target)} is not runtime-observable in compiled code; use Crank.Domain.Pure static checks for this call"
  end

  defp reject_ambiguous_target!(target, arities) do
    suggestions = Enum.map_join(arities, ", ", &inspect(put_elem(target, 2, &1)))

    raise ArgumentError,
          "forbidden trace target #{inspect(target)} has no single runtime-observable wildcard; use exact targets: #{suggestions}"
  end

  defp prefix_tracker(forbidden) do
    Enum.find_value(forbidden, fn
      {@default_prefix_tracker, token} when is_reference(token) -> token
      _other -> nil
    end)
  end

  defp preload_target({@default_prefix_tracker, token}) when is_reference(token), do: :ok
  defp preload_target({@required_target, target}), do: preload_target(target)

  # Split into (a) `preload_target` — runs in the caller's process,
  # uses `:erlang.module_loaded/1` (BIF, no roundtrip) before falling
  # back to `Code.ensure_loaded/1`; and (b) `arm_pattern` — runs inside
  # a single batched Coordinator call, just the cheap `:trace.function/4`
  # invocation. `:trace.function/4` returns 0 silently if the module
  # isn't loaded yet, so preloading is required to actually arm the
  # pattern.
  defp preload_target(mod) when is_atom(mod), do: ensure_loaded_fast(mod)
  defp preload_target({m, _, _}) when is_atom(m), do: ensure_loaded_fast(m)

  defp ensure_loaded_fast(mod) do
    if :erlang.module_loaded(mod) do
      :ok
    else
      _ = Code.ensure_loaded(mod)
      :ok
    end
  end

  # ── Collection loop ───────────────────────────────────────────────────────

  # Guardian owns the deadline and kills the exact generation even when this
  # collector is suspended. The outer selective receive skips any call/GC
  # backlog to consume authenticated result/DOWN evidence first; the inner
  # receive consumes one trace event only when no terminal evidence is queued.
  defp collect_loop(worker, monitor_ref, ctx, trace_acc, result, heap_limit_hit?) do
    %{guardian: guardian, gmon: gmon, result_ref: result_ref} = ctx

    receive do
      {:crank_trace_result, ^result_ref, ^worker, captured, dict_before, dict_after, atom_before,
       atom_after, sensitive_before_reset, completed_at} ->
        collect_result(
          worker,
          monitor_ref,
          ctx,
          trace_acc,
          result,
          heap_limit_hit?,
          {captured, dict_before, dict_after, atom_before, atom_after, sensitive_before_reset,
           completed_at}
        )

      {:DOWN, ^gmon, :process, ^guardian, reason} ->
        send(self(), {:DOWN, gmon, :process, guardian, reason})
        exit(killed_or_guardian_down(reason))

      {:DOWN, ^monitor_ref, :process, ^worker, reason} ->
        finalize_worker_down(
          worker,
          monitor_ref,
          reason,
          result,
          trace_acc,
          heap_limit_hit?,
          ctx
        )
    after
      0 -> receive_trace(worker, monitor_ref, ctx, trace_acc, result, heap_limit_hit?)
    end
  end

  defp receive_trace(worker, monitor_ref, ctx, trace_acc, result, heap_limit_hit?) do
    %{
      guardian: guardian,
      gmon: gmon,
      result_ref: result_ref,
      default_prefix_tracker: prefix_tracker
    } = ctx

    receive do
      {:trace, ^worker, :call, {m, f, a}, ^prefix_tracker}
      when not is_nil(prefix_tracker) and is_atom(m) and is_atom(f) and is_integer(a) and a >= 0 ->
        collect_loop(
          worker,
          monitor_ref,
          ctx,
          maybe_collect_cold_prefix_call(trace_acc, {m, f, a}),
          result,
          heap_limit_hit?
        )

      {:trace, ^worker, :call, mfa} ->
        collect_loop(
          worker,
          monitor_ref,
          ctx,
          [{:call, mfa} | trace_acc],
          result,
          heap_limit_hit?
        )

      {:trace, ^worker, :return_to, return_mfa} ->
        collect_loop(
          worker,
          monitor_ref,
          ctx,
          reconcile_return_to(trace_acc, return_mfa),
          result,
          heap_limit_hit?
        )

      {:trace, ^worker, :gc_max_heap_size, _info} ->
        collect_loop(worker, monitor_ref, ctx, trace_acc, result, true)

      {:trace, ^worker, gc_event, _info}
      when gc_event in [:gc_minor_end, :gc_major_end] ->
        collect_loop(worker, monitor_ref, ctx, trace_acc, result, false)

      {:trace, ^worker, gc_event, _info}
      when gc_event in [:gc_minor_start, :gc_major_start] ->
        collect_loop(worker, monitor_ref, ctx, trace_acc, result, heap_limit_hit?)

      {:crank_trace_result, ^result_ref, ^worker, captured, dict_before, dict_after, atom_before,
       atom_after, sensitive_before_reset, completed_at} ->
        collect_result(
          worker,
          monitor_ref,
          ctx,
          trace_acc,
          result,
          heap_limit_hit?,
          {captured, dict_before, dict_after, atom_before, atom_after, sensitive_before_reset,
           completed_at}
        )

      {:DOWN, ^gmon, :process, ^guardian, reason} ->
        send(self(), {:DOWN, gmon, :process, guardian, reason})
        exit(killed_or_guardian_down(reason))

      {:DOWN, ^monitor_ref, :process, ^worker, reason} ->
        finalize_worker_down(
          worker,
          monitor_ref,
          reason,
          result,
          trace_acc,
          heap_limit_hit?,
          ctx
        )
    end
  end

  defp collect_result(
         worker,
         monitor_ref,
         ctx,
         trace_acc,
         :no_result,
         heap_limit_hit?,
         payload
       ) do
    collect_loop(
      worker,
      monitor_ref,
      ctx,
      trace_acc,
      {:result, payload},
      heap_limit_hit?
    )
  end

  defp collect_result(
         _worker,
         _monitor_ref,
         _ctx,
         _trace_acc,
         {:result, _payload},
         _heap_limit_hit?,
         _duplicate
       ) do
    exit({:worker_protocol, :duplicate_result})
  end

  defp finalize_worker_down(
         worker,
         _monitor_ref,
         reason,
         result,
         trace_acc,
         heap_limit_hit?,
         ctx
       ) do
    %{guardian: guardian, gmon: gmon, allow: allow} = ctx

    retirement = retire_trace(ctx, worker, result)
    exit_if_guardian_dead(guardian, gmon)
    {final_trace, heap_limit_hit?} = drain_trace(worker, trace_acc, heap_limit_hit?, ctx)

    final_trace =
      final_trace
      |> Enum.reverse()
      |> normalize_terminal_trace(reason, result, ctx.check_atom_table)

    cond do
      reason == :killed and heap_limit_hit? ->
        {:resource_exhausted, :heap, final_trace}

      retirement_deadline_status(retirement) == :expired ->
        {:resource_exhausted, :timeout, final_trace}

      preserve_captured_exception?(result, retirement) ->
        finalize_down(
          reason,
          result,
          final_trace,
          allow,
          guardian,
          heap_limit_hit?
        )

      match?({:ok, :within_deadline}, retirement) ->
        finalize_down(
          reason,
          result,
          final_trace,
          allow,
          guardian,
          heap_limit_hit?
        )

      match?({:timeout, :within_deadline}, retirement) ->
        {:resource_exhausted, :trace_sync_timeout, final_trace}

      match?({{:error, _reason}, :within_deadline}, retirement) ->
        {{:error, retirement_reason}, :within_deadline} = retirement
        raise ArgumentError, "Guardian.retire failed: #{inspect(retirement_reason)}"
    end
  end

  defp retirement_deadline_status({_attestation, deadline_status}), do: deadline_status

  defp captured_exception?(
         {:result,
          {{:raised, _kind, _reason, _stacktrace}, _dict_before, _dict_after, _atom_before,
           _atom_after, _sensitive_before_reset, _completed_at}}
       ),
       do: true

  defp captured_exception?(_result), do: false

  defp preserve_captured_exception?(result, retirement) do
    captured_exception?(result) and attestation_only_or_successful?(retirement)
  end

  defp attestation_only_or_successful?({:ok, :within_deadline}), do: true
  defp attestation_only_or_successful?({:timeout, :within_deadline}), do: true

  defp attestation_only_or_successful?({{:error, :trace_delivery_failed}, :within_deadline}),
    do: true

  defp attestation_only_or_successful?(_retirement), do: false

  defp monotonic_ms, do: :erlang.monotonic_time(:millisecond)

  # Flush is the synchronisation barrier between the BEAM's per-session
  # trace buffer and our mailbox. Under normal conditions it completes
  # in microseconds. The 5-second cap is generous to absorb legitimate
  # scheduler pressure (CI under high concurrency); a timeout here
  # almost always indicates a genuinely overloaded VM, not a happy
  # path.
  #
  # Returns `:ok` on confirmation, `:timeout` if the deadline was
  # reached without confirmation. Callers must NOT finalize a normal
  # verdict on `:timeout` — the trace is partial and the verdict
  # would be unreliable. `[:crank, :purity_trace, :flush_timeout]`
  # telemetry still fires for monitoring/debugging.
  @flush_timeout_ms 5_000
  defp retire_trace(ctx, worker, result) do
    started_at = monotonic_ms()

    case guardian_retire(ctx, worker, completion_time(result)) do
      {:ok, deadline_status} ->
        {:ok, deadline_status}

      {:timeout, deadline_status} ->
        :telemetry.execute(
          [:crank, :purity_trace, :flush_timeout],
          %{elapsed_ms: monotonic_ms() - started_at},
          %{worker: worker, timeout_ms: @flush_timeout_ms}
        )

        {:timeout, deadline_status}

      {{:error, reason}, deadline_status} ->
        {{:error, reason}, deadline_status}
    end
  end

  defp completion_time(:no_result), do: :no_completion

  defp completion_time(
         {:result,
          {_captured, _dict_before, _dict_after, _atom_before, _atom_after,
           _sensitive_before_reset, completed_at}}
       ),
       do: completed_at

  defp guardian_retire(ctx, worker, completion) do
    Guardian.retire(ctx.guardian, ctx.gen, worker, ctx.result_ref, completion)
  catch
    :exit, reason ->
      exit_if_guardian_dead(ctx.guardian, ctx.gmon)
      exit(reason)
  end

  defp drain_trace(worker, acc, heap_limit_hit?, ctx) do
    prefix_tracker = ctx.default_prefix_tracker

    receive do
      {:trace, ^worker, :call, {m, f, a}, ^prefix_tracker}
      when not is_nil(prefix_tracker) and is_atom(m) and is_atom(f) and is_integer(a) and a >= 0 ->
        drain_trace(
          worker,
          maybe_collect_cold_prefix_call(acc, {m, f, a}),
          heap_limit_hit?,
          ctx
        )

      {:trace, ^worker, :call, mfa} ->
        drain_trace(worker, [{:call, mfa} | acc], heap_limit_hit?, ctx)

      {:trace, ^worker, :return_to, return_mfa} ->
        drain_trace(worker, reconcile_return_to(acc, return_mfa), heap_limit_hit?, ctx)

      {:trace, ^worker, :gc_max_heap_size, _info} ->
        drain_trace(worker, acc, true, ctx)

      {:trace, ^worker, gc_event, _info}
      when gc_event in [:gc_minor_end, :gc_major_end] ->
        drain_trace(worker, acc, false, ctx)

      {:trace, ^worker, gc_event, _info}
      when gc_event in [:gc_minor_start, :gc_major_start] ->
        drain_trace(worker, acc, heap_limit_hit?, ctx)
    after
      0 -> {acc, heap_limit_hit?}
    end
  end

  defp maybe_collect_cold_prefix_call(acc, {m, f, a}) do
    if Blacklist.runtime_prefix_module?(m), do: [{:call, {m, f, a}} | acc], else: acc
  end

  defp normalize_terminal_trace(
         trace,
         _reason,
         {:result,
          {_captured, _dict_before, _dict_after, _atom_before, _atom_after,
           sensitive_before_reset, _completed_at}},
         check_atom_table
       ),
       do: normalize_worker_trace(trace, check_atom_table, sensitive_before_reset)

  defp normalize_terminal_trace(trace, _reason, _result, check_atom_table),
    do: normalize_partial_worker_trace(trace, check_atom_table)

  defp normalize_worker_trace(trace, check_atom_table, sensitive_before_reset) do
    trace = strip_last(trace, {:call, {:erlang, :monotonic_time, 0}})
    trace = maybe_strip_sensitive_reset(trace, sensitive_before_reset)
    trace = strip_wrapper_pair(trace, {:call, {:erlang, :get_keys, 0}})

    if check_atom_table do
      strip_wrapper_pair(trace, {:call, {:erlang, :system_info, 1}})
    else
      trace
    end
  end

  defp maybe_strip_sensitive_reset(trace, false),
    do: strip_last(trace, {:call, {:erlang, :process_flag, 2}})

  defp maybe_strip_sensitive_reset(trace, true), do: trace

  defp normalize_partial_worker_trace(trace, check_atom_table) do
    trace = strip_first(trace, {:call, {:erlang, :get_keys, 0}})

    if check_atom_table do
      strip_first(trace, {:call, {:erlang, :system_info, 1}})
    else
      trace
    end
  end

  defp reconcile_return_to(
         [{:call, {:persistent_term, :get, arity}} | rest],
         {loader, _function, _return_arity}
       )
       when arity in [1, 2] and loader in [:code_server, :erl_prim_loader],
       do: rest

  defp reconcile_return_to(
         [{:call, {:erlang, :whereis, 1}} | rest],
         {loader, _function, _return_arity}
       )
       when loader in [:code_server, :erl_prim_loader, :error_handler],
       do: rest

  defp reconcile_return_to(
         [{:call, {:erlang, function, arity}} | rest],
         {:code_server, :call, 1}
       )
       when function in [:monitor, :demonitor] and arity == 2,
       do: rest

  defp reconcile_return_to(trace, _return_mfa), do: trace

  defp strip_first(trace, target) do
    case Enum.split_while(trace, &(&1 != target)) do
      {_before, []} -> trace
      {before, [_target | rest]} -> before ++ rest
    end
  end

  defp strip_last(trace, target) do
    trace
    |> Enum.reverse()
    |> strip_first(target)
    |> Enum.reverse()
  end

  defp strip_wrapper_pair(trace, target) do
    indexes =
      trace
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {^target, index} -> [index]
        {_event, _index} -> []
      end)

    case indexes do
      [first, second | rest] ->
        last = List.last(rest, second)

        trace
        |> Enum.with_index()
        |> Enum.reject(fn {_event, index} -> index in [first, last] end)
        |> Enum.map(&elem(&1, 0))

      _ ->
        trace
    end
  end

  # ── Verdict construction ──────────────────────────────────────────────────

  defp finalize_down(
         _reason,
         {:result,
          {captured, dict_before, dict_after, atom_before, atom_after, _sensitive_before_reset,
           _completed_at}},
         trace,
         allow,
         _guardian,
         _heap_limit_hit?
       ) do
    case captured do
      {:ok, result} ->
        finalize_ok(result, trace, allow, dict_before, dict_after, atom_before, atom_after)

      {:raised, kind, reason, stacktrace} ->
        # Re-raise inside the caller so the user sees their original
        # exception with its stacktrace, not a fabricated "heap exhausted"
        # verdict. Trace events captured before the raise are discarded
        # — they belong to a function call that did not complete.
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  # The BEAM kills the worker with reason `:killed` when the
  # `Process.flag(:max_heap_size, %{kill: true})` cap is hit.
  defp finalize_down(:killed, :no_result, trace, _allow, guardian, true) do
    if Process.alive?(guardian) do
      {:resource_exhausted, :heap, trace}
    else
      exit(:killed)
    end
  end

  defp finalize_down(:killed, :no_result, _trace, _allow, _guardian, false), do: exit(:killed)

  # Shouldn't happen on supported releases — kept as a safety net for
  # any historical OTP that produced this shape. If we get here on a
  # current release, the worker died for a reason we did not expect;
  # propagate it so the failure is visible rather than masked.
  defp finalize_down(:normal, :no_result, _trace, _allow, _guardian, _heap_limit_hit?),
    do: exit({:worker_protocol, :missing_result})

  defp finalize_down(reason, :no_result, _trace, _allow, _guardian, _heap_limit_hit?),
    do: exit(reason)

  defp killed_or_guardian_down(:killed), do: :killed
  defp killed_or_guardian_down(reason), do: {:guardian_down, reason}

  defp exit_if_guardian_dead(guardian, gmon) do
    unless Process.alive?(guardian) do
      receive do
        {:DOWN, ^gmon, :process, ^guardian, reason} ->
          send(self(), {:DOWN, gmon, :process, guardian, reason})
          exit(killed_or_guardian_down(reason))
      end
    end
  end

  defp finalize_ok(result, trace, allow, dict_before, dict_after, atom_before, atom_after) do
    impurity = build_impurity_violations(trace, allow)

    diffs =
      maybe_dict_violation(MapSet.new(dict_before), MapSet.new(dict_after)) ++
        maybe_atom_violation(atom_before, atom_after)

    case impurity ++ diffs do
      [] -> {:ok, result, trace}
      violations -> {:impurity, violations, trace}
    end
  end

  defp build_impurity_violations(trace, allow) do
    trace
    |> Enum.flat_map(fn
      {:call, {m, f, a}} -> [{m, f, normalize_arity(a)}]
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.reject(fn mfa -> allowed?(mfa, allow) end)
    |> Enum.map(&build_violation/1)
  end

  defp normalize_arity(args) when is_list(args), do: length(args)
  defp normalize_arity(arity) when is_integer(arity), do: arity

  defp allowed?({:erlang, :process_flag, 2}, _allow), do: false

  defp allowed?({m, f, a}, allow) do
    Enum.any?(allow, fn
      {am, af, aa, _opts} ->
        match_one(am, m) and match_one(af, f) and match_one(aa, a)

      _ ->
        false
    end)
  end

  defp match_one(:_, _), do: true
  defp match_one(x, x), do: true
  defp match_one(_, _), do: false

  defp build_violation({m, f, a}) do
    Errors.build("CRANK_PURITY_007",
      violating_call: %{module: m, function: f, arity: a},
      context: "Runtime trace observed #{format_mfa(m, f, a)} during traced turn",
      metadata: %{layer: :runtime}
    )
  end

  defp format_mfa(m, f, a) when is_atom(m) do
    case Atom.to_string(m) do
      "Elixir." <> elixir_mod -> "#{elixir_mod}.#{f}/#{a}"
      erlang_mod -> ":#{erlang_mod}.#{f}/#{a}"
    end
  end

  defp maybe_dict_violation(before_set, after_set) do
    if MapSet.equal?(before_set, after_set) do
      []
    else
      # Codex review #26 (2026-05-08): the set differences were
      # inverted — `added` was computed as `before \ after` (which
      # is what was REMOVED) and vice versa. Detection still
      # fired but the violation context/metadata sent responders
      # toward the wrong cleanup. Correct semantics:
      # `added` = keys present after but not before;
      # `removed` = keys present before but not after.
      added = after_set |> MapSet.difference(before_set) |> MapSet.to_list()
      removed = before_set |> MapSet.difference(after_set) |> MapSet.to_list()

      [
        Errors.build("CRANK_TRACE_002",
          context:
            "Process dictionary mutated during turn. Added: #{inspect(added)}; removed: #{inspect(removed)}",
          metadata: %{added: added, removed: removed, layer: :runtime}
        )
      ]
    end
  end

  defp maybe_atom_violation(before_count, after_count) when after_count > before_count do
    [
      Errors.build("CRANK_TRACE_001",
        context:
          "Atom count grew by #{after_count - before_count} during traced turn (atom-table mutation)",
        metadata: %{growth: after_count - before_count, layer: :runtime}
      )
    ]
  end

  defp maybe_atom_violation(_, _), do: []

  # ── Allow-list validation + telemetry ─────────────────────────────────────

  defp normalize_allow!(allow) when is_list(allow) do
    Enum.map(allow, fn
      {m, f, a, opts} = entry
      when is_atom(m) and is_atom(f) and
             (a == :_ or (is_integer(a) and a >= 0)) and is_list(opts) ->
        case Keyword.fetch(opts, :reason) do
          {:ok, reason} when is_binary(reason) and reason != "" ->
            normalize_allow_target(entry, m, f, a, opts)

          _ ->
            raise ArgumentError,
                  "Crank.PurityTrace :allow entry requires a non-empty :reason — got #{inspect(opts)}"
        end

      bad ->
        raise ArgumentError,
              "Crank.PurityTrace :allow entry must be {module|:_, function|:_, arity|:_, [reason: ...]}, got: #{inspect(bad)}"
    end)
  end

  defp normalize_allow!(bad) do
    raise ArgumentError,
          "Crank.PurityTrace :allow must be a list, got: #{inspect(bad)}"
  end

  defp normalize_allow_target(entry, :_, _function, _arity, _opts), do: entry
  defp normalize_allow_target(entry, _module, :_, _arity, _opts), do: entry

  defp normalize_allow_target(_entry, module, function, arity, opts) do
    {runtime_module, runtime_function, runtime_arity} =
      normalize_forbidden_target!({module, function, arity})

    {runtime_module, runtime_function, runtime_arity, opts}
  end

  defp emit_allow_telemetry(allow) do
    Enum.each(allow, fn {m, f, a, opts} ->
      :telemetry.execute(
        [:crank, :suppression],
        %{count: 1},
        %{
          layer: :c,
          module: m,
          function: f,
          arity: a,
          reason: Keyword.get(opts, :reason)
        }
      )
    end)
  end
end
