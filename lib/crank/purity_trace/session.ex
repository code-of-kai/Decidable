defmodule Crank.PurityTrace.Session do
  @moduledoc false

  # Private extract of the PurityTrace engine. Public facade delegates
  # `trace_pure/2` here. `trace/2` and the first nonempty sequence worker share
  # one Coordinator round-trip: create + arm + attach. Later sequence workers
  # attach separately. Step results are strictly `{:cont, next} | {:halt, payload}`.
  # The parent prefix includes the initial machine, matching PropertyTest acc-before.

  alias Crank.Errors
  alias Crank.PurityTrace
  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.Guardian

  @default_timeout 1_000
  @default_max_heap_size_bytes 10_000_000
  @flush_timeout_ms 5_000

  @spec trace((-> term()), keyword()) :: Crank.PurityTrace.result()
  def trace(fun, opts) when is_function(fun, 0) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_heap_bytes = Keyword.get(opts, :max_heap_size, @default_max_heap_size_bytes)
    forbidden = Keyword.get(opts, :forbidden_modules, PurityTrace.default_forbidden_targets())
    allow = Keyword.get(opts, :allow, [])
    check_atom_table = Keyword.get(opts, :atom_table_check, false)

    validate_allow!(allow)
    emit_allow_telemetry(allow)

    parent = self()
    heap_words = div(max_heap_bytes, :erlang.system_info(:wordsize))

    Enum.each(forbidden, &preload_target/1)
    coordinator = required_coordinator!()
    {:ok, guardian, op_ref} = Guardian.start(parent, coordinator)
    gmon = Process.monitor(guardian)

    try do
      {session, worker, gen} =
        Guardian.setup(guardian, parent, forbidden, fun, heap_words, check_atom_table)

      collect_attached(worker, session, timeout, allow, guardian, gen, gmon)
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
    forbidden = Keyword.get(opts, :forbidden_modules, PurityTrace.default_forbidden_targets())
    allow = Keyword.get(opts, :allow, [])
    check_atom_table = Keyword.get(opts, :atom_table_check, false)

    validate_allow!(allow)

    parent = self()
    heap_words = div(max_heap_bytes, :erlang.system_info(:wordsize))
    [first | rest] = events

    Enum.each(forbidden, &preload_target/1)
    emit_allow_telemetry(allow)
    coordinator = required_coordinator!()
    {:ok, guardian, op_ref} = Guardian.start(parent, coordinator)
    gmon = Process.monitor(guardian)

    try do
      {session, first_worker, gen} =
        Guardian.setup(
          guardian,
          parent,
          forbidden,
          close_current(step, initial, first),
          heap_words,
          check_atom_table
        )

      scan_from_attached(
        first,
        rest,
        initial,
        first_worker,
        gen,
        step,
        session,
        heap_words,
        check_atom_table,
        timeout,
        allow,
        guardian,
        gmon
      )
    after
      barrier_close(coordinator, op_ref, guardian, gmon)
    end
  end

  # ── Worker process ────────────────────────────────────────────────────────

  defp close_current(step, current, event) do
    fn -> step.(current, event) end
  end

  defp required_coordinator! do
    case Process.whereis(Coordinator) do
      pid when is_pid(pid) ->
        pid

      _ ->
        raise ArgumentError, "PurityTrace Coordinator is not running"
    end
  end

  defp barrier_close(coordinator, op_ref, guardian, gmon) do
    close_result =
      try do
        Coordinator.close(coordinator, op_ref, guardian)
      catch
        kind, reason ->
          join_guardian(guardian, gmon)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    join_guardian(guardian, gmon)

    case close_result do
      :ok ->
        :ok

      {:error, :session_already_gone} ->
        raise ArgumentError, "Coordinator.close found session already gone"

      other ->
        raise ArgumentError, "Coordinator.close failed: #{inspect(other)}"
    end
  end

  defp join_guardian(guardian, gmon) do
    if Process.alive?(guardian) do
      try do
        GenServer.stop(guardian, :normal, :infinity)
      catch
        :exit, _ -> :ok
      end
    end

    receive do
      {:DOWN, ^gmon, :process, ^guardian, :killed} ->
        exit(:killed)

      {:DOWN, ^gmon, :process, ^guardian, reason}
      when reason in [:normal, :shutdown] or
             (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
        :ok

      {:DOWN, ^gmon, :process, ^guardian, reason} ->
        exit({:guardian_down, reason})
    end
  end

  defp scan_from_attached(
         first_event,
         rest,
         initial,
         first_worker,
         gen,
         step,
         session,
         heap_words,
         check_atom_table,
         timeout,
         allow,
         guardian,
         gmon
       ) do
    case decide_step(
           collect_attached(first_worker, session, timeout, allow, guardian, gen, gmon),
           first_event,
           [initial]
         ) do
      {:continue, current, acc} ->
        result =
          Enum.reduce_while(rest, {:scan, current, acc}, fn event, {:scan, current, acc} ->
            emit_allow_telemetry(allow)

            case run_step(
                   step,
                   current,
                   event,
                   acc,
                   session,
                   heap_words,
                   check_atom_table,
                   timeout,
                   allow,
                   guardian,
                   gmon
                 ) do
              {:continue, next, new_acc} ->
                {:cont, {:scan, next, new_acc}}

              other ->
                {:halt, other}
            end
          end)

        case result do
          {:scan, last, acc} -> {:ok, last, Enum.reverse(acc)}
          other -> other
        end

      other ->
        other
    end
  end

  defp run_step(
         step,
         current,
         event,
         acc,
         session,
         heap_words,
         check_atom_table,
         timeout,
         allow,
         guardian,
         gmon
       ) do
    case Guardian.replace(
           guardian,
           close_current(step, current, event),
           heap_words,
           check_atom_table
         ) do
      {worker, gen} when is_pid(worker) and is_integer(gen) ->
        decide_step(
          collect_attached(worker, session, timeout, allow, guardian, gen, gmon),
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

  defp collect_attached(worker, session, timeout, allow, guardian, gen, gmon) do
    monitor_ref = Process.monitor(worker)

    try do
      send(worker, :start)
      collect_loop(worker, monitor_ref, timeout, [], allow, session, guardian, gen, gmon)
    after
      Process.demonitor(monitor_ref, [:flush])
    end
  end

  # ── Pattern setup ─────────────────────────────────────────────────────────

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

  defp collect_loop(worker, monitor_ref, timeout, trace_acc, allow, session, guardian, gen, gmon) do
    deadline = compute_deadline(timeout)
    do_collect(worker, monitor_ref, deadline, trace_acc, allow, session, guardian, gen, gmon)
  end

  # `:infinity` is a valid Erlang timeout shape and was previously
  # accepted by the `receive ... after timeout` form. Preserve that
  # contract: when no deadline is configured, we still iterate but
  # the after-clause uses `:infinity` directly.
  defp compute_deadline(:infinity), do: :infinity

  defp compute_deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: monotonic_ms() + timeout

  # Each iteration computes the *remaining* time until the absolute
  # deadline rather than using the original timeout. Without this, a
  # user fun that emits traced calls forever resets the after-clock on
  # every message and the timeout path is unreachable. With absolute
  # deadlines, the timeout fires regardless of trace volume.
  defp do_collect(worker, monitor_ref, deadline, trace_acc, allow, session, guardian, gen, gmon) do
    remaining = remaining_ms(deadline)

    receive do
      {:trace, ^worker, :call, mfa} ->
        do_collect(
          worker,
          monitor_ref,
          deadline,
          [{:call, mfa} | trace_acc],
          allow,
          session,
          guardian,
          gen,
          gmon
        )

      {:trace, ^worker, :return_to, _} ->
        do_collect(
          worker,
          monitor_ref,
          deadline,
          trace_acc,
          allow,
          session,
          guardian,
          gen,
          gmon
        )

      {:DOWN, ^gmon, :process, ^guardian, reason} ->
        send(self(), {:DOWN, gmon, :process, guardian, reason})
        exit(killed_or_guardian_down(reason))

      {:DOWN, ^monitor_ref, :process, ^worker, reason} ->
        case flush_trace(session, worker) do
          :ok ->
            exit_if_guardian_dead(guardian, gmon)

            :ok = Guardian.retire(guardian, gen, worker)
            final_trace = drain_trace(worker, trace_acc)
            finalize_down(reason, Enum.reverse(final_trace), allow, guardian)

          :timeout ->
            exit_if_guardian_dead(guardian, gmon)

            final_trace = drain_trace(worker, trace_acc)
            {:resource_exhausted, :trace_sync_timeout, Enum.reverse(final_trace)}
        end
    after
      remaining ->
        exit_if_guardian_dead(guardian, gmon)

        case Guardian.kill_current(guardian, gen, worker) do
          :ok ->
            receive do
              {:DOWN, ^gmon, :process, ^guardian, reason} ->
                send(self(), {:DOWN, gmon, :process, guardian, reason})
                exit(killed_or_guardian_down(reason))

              {:DOWN, ^monitor_ref, :process, ^worker, _} ->
                :ok
            end

          {:error, reason} ->
            raise ArgumentError,
                  "Guardian.kill_current rejected (#{inspect(reason)}) for #{inspect(worker)}"
        end

        case flush_trace(session, worker) do
          :ok ->
            exit_if_guardian_dead(guardian, gmon)

            :ok = Guardian.retire(guardian, gen, worker)

          _ ->
            exit_if_guardian_dead(guardian, gmon)
        end

        final_trace = drain_trace(worker, trace_acc)
        {:resource_exhausted, :timeout, Enum.reverse(final_trace)}
    end
  end

  defp remaining_ms(:infinity), do: :infinity
  defp remaining_ms(deadline), do: max(deadline - monotonic_ms(), 0)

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
  defp flush_trace(session, worker) do
    # `:trace.delivered/2` posts the reply `{:trace_delivered, worker, ref}`
    # to the caller's mailbox. Call it directly from this process (not
    # through the coordinator), or the reply ends up in the wrong inbox.
    flush_ref = :trace.delivered(session, worker)
    started_at = monotonic_ms()

    receive do
      {:trace_delivered, ^worker, ^flush_ref} -> :ok
    after
      @flush_timeout_ms ->
        :telemetry.execute(
          [:crank, :purity_trace, :flush_timeout],
          %{elapsed_ms: monotonic_ms() - started_at},
          %{worker: worker, session: session, timeout_ms: @flush_timeout_ms}
        )

        :timeout
    end
  end

  defp drain_trace(worker, acc) do
    receive do
      {:trace, ^worker, :call, mfa} ->
        drain_trace(worker, [{:call, mfa} | acc])

      {:trace, ^worker, :return_to, _} ->
        drain_trace(worker, acc)
    after
      0 -> acc
    end
  end

  # ── Verdict construction ──────────────────────────────────────────────────

  defp finalize_down(
         {:crank_trace_result, captured, dict_before, dict_after, atom_before, atom_after},
         trace,
         allow,
         _guardian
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
  defp finalize_down(:killed, trace, _allow, guardian) do
    if Process.alive?(guardian) do
      {:resource_exhausted, :heap, trace}
    else
      exit(:killed)
    end
  end

  # Shouldn't happen on supported releases — kept as a safety net for
  # any historical OTP that produced this shape. If we get here on a
  # current release, the worker died for a reason we did not expect;
  # propagate it so the failure is visible rather than masked.
  defp finalize_down(reason, _trace, _allow, _guardian), do: exit(reason)

  defp killed_or_guardian_down(:killed), do: :killed
  defp killed_or_guardian_down(reason), do: {:guardian_down, reason}

  defp exit_if_guardian_dead(guardian, gmon) do
    unless Process.alive?(guardian) do
      receive do
        {:DOWN, ^gmon, :process, ^guardian, reason} ->
          send(self(), {:DOWN, gmon, :process, guardian, reason})
          exit(killed_or_guardian_down(reason))
      after
        0 ->
          exit(:killed)
      end
    end
  end

  defp finalize_ok(result, trace, allow, dict_before, dict_after, atom_before, atom_after) do
    impurity = build_impurity_violations(trace, allow)

    diffs =
      maybe_dict_violation(dict_before, dict_after) ++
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
    |> Enum.reject(&bookkeeping?/1)
    |> Enum.uniq()
    |> Enum.reject(fn mfa -> allowed?(mfa, allow) end)
    |> Enum.map(&build_violation/1)
  end

  defp normalize_arity(args) when is_list(args), do: length(args)
  defp normalize_arity(arity) when is_integer(arity), do: arity

  # The worker takes process-dict and atom-count snapshots after fun.() to
  # produce the trace_001 / trace_002 diff signals. Those bookkeeping calls
  # are themselves visible to the trace if a user-supplied forbidden list
  # includes Process or :erlang. They are not violations of the user's code.
  defp bookkeeping?({Process, :get_keys, _}), do: true
  defp bookkeeping?({:erlang, :system_info, _}), do: true
  defp bookkeeping?(_), do: false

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

  defp validate_allow!(allow) do
    Enum.each(allow, fn
      {_m, _f, _a, opts} when is_list(opts) ->
        case Keyword.fetch(opts, :reason) do
          {:ok, reason} when is_binary(reason) and reason != "" ->
            :ok

          _ ->
            raise ArgumentError,
                  "Crank.PurityTrace :allow entry requires a non-empty :reason — got #{inspect(opts)}"
        end

      bad ->
        raise ArgumentError,
              "Crank.PurityTrace :allow entry must be {module|:_, function|:_, arity|:_, [reason: ...]}, got: #{inspect(bad)}"
    end)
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
