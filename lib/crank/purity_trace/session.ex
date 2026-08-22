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

    # Pre-load forbidden targets in the caller's process so
    # `:trace.function/4` arms (it returns 0 silently for unloaded
    # modules). Done outside the Coordinator to avoid blocking it on
    # `:code_server.call/1`. Spawn only after preload succeeds so a
    # malformed target cannot leak a paused worker.
    Enum.each(forbidden, &preload_target/1)
    worker = spawn_paused_worker(fun, heap_words, check_atom_table)

    # One Coordinator round-trip for create + arm + attach. Splitting
    # attach into a second exec saturates the Coordinator mailbox under
    # parallel property tests (CI run 25586902676).
    with_attached_session(parent, forbidden, worker, fn session ->
      collect_attached(worker, session, timeout, allow)
    end)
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
    first_worker = spawn_step(step, initial, first, heap_words, check_atom_table)

    with_attached_session(parent, forbidden, first_worker, fn session ->
      scan_from_attached(
        first,
        rest,
        initial,
        first_worker,
        step,
        session,
        heap_words,
        check_atom_table,
        timeout,
        allow
      )
    end)
  end

  # ── Worker process ────────────────────────────────────────────────────────

  defp spawn_paused_worker(fun, heap_words, check_atom_table) do
    spawn(fn ->
      # Set heap cap BEFORE the receive so it is in effect for fun.()
      # and so the call is not visible to the trace (trace attaches later).
      Process.flag(:max_heap_size, %{size: heap_words, kill: true})

      receive do
        :start -> :ok
      end

      # Yield to the BEAM scheduler so any pending trace-pattern updates
      # propagate before we run user code. Empirically necessary on OTP
      # 26-28 to drive the residual trace-loss rate from ~1% down to 0%
      # under high concurrency: `:trace.process/4` returns synchronously
      # but the per-scheduler trace state can lag by a few reductions.
      :erlang.yield()

      dict_before = MapSet.new(Process.get_keys())

      atom_before =
        if check_atom_table, do: :erlang.system_info(:atom_count), else: 0

      # Capture the user code's outcome so the caller can re-raise with
      # the original kind/reason/stacktrace. Without this, exceptions
      # surface as a bare `:killed` or unknown exit reason and get
      # misreported as heap exhaustion.
      captured =
        try do
          {:ok, fun.()}
        rescue
          e -> {:raised, :error, e, __STACKTRACE__}
        catch
          kind, reason when kind in [:exit, :throw] ->
            {:raised, kind, reason, __STACKTRACE__}
        end

      dict_after = MapSet.new(Process.get_keys())

      atom_after =
        if check_atom_table, do: :erlang.system_info(:atom_count), else: 0

      # Convey result + diagnostics through the exit reason. This avoids
      # using `send/2`, which would require :erlang.send tracing rules.
      exit({:crank_trace_result, captured, dict_before, dict_after, atom_before, atom_after})
    end)
  end

  # Separate function so the worker closure env is step + current + event.
  # A nested fun in the parent scan would also capture the successful-machine
  # prefix, and spawn copies that whole env.
  defp close_current(step, current, event) do
    fn -> step.(current, event) end
  end

  defp spawn_step(step, current, event, heap_words, check_atom_table) do
    spawn_paused_worker(close_current(step, current, event), heap_words, check_atom_table)
  end

  defp coord(fun) when is_function(fun, 0) do
    case Coordinator.exec(fn ->
           try do
             {:ok, fun.()}
           catch
             kind, reason -> {:failed, kind, reason, __STACKTRACE__}
           end
         end) do
      {:ok, result} ->
        result

      {:failed, kind, reason, stack} ->
        :erlang.raise(kind, reason, stack)
    end
  end

  defp open_session(parent, forbidden, first_worker) do
    case coord(fn ->
           s = :trace.session_create(:crank_purity_trace, parent, [])

           try do
             Enum.each(forbidden, &arm_pattern(s, &1))
             1 = :trace.process(s, first_worker, true, [:call, :arity])
             {:ok, s}
           catch
             kind, reason ->
               true = :trace.session_destroy(s)
               {:failed, kind, reason, __STACKTRACE__}
           end
         end) do
      {:ok, session} ->
        session

      {:failed, kind, reason, stack} ->
        :erlang.raise(kind, reason, stack)
    end
  end

  defp with_attached_session(parent, forbidden, first_worker, fun) do
    try do
      session = open_session(parent, forbidden, first_worker)

      try do
        fun.(session)
      after
        true = coord(fn -> :trace.session_destroy(session) end)
      end
    after
      terminate_and_await_down(first_worker)
    end
  end

  defp scan_from_attached(
         first_event,
         rest,
         initial,
         first_worker,
         step,
         session,
         heap_words,
         check_atom_table,
         timeout,
         allow
       ) do
    case decide_step(collect_attached(first_worker, session, timeout, allow), first_event, [
           initial
         ]) do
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
                   allow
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

  defp run_step(step, current, event, acc, session, heap_words, check_atom_table, timeout, allow) do
    worker = spawn_step(step, current, event, heap_words, check_atom_table)
    decide_step(attach_and_collect(worker, session, timeout, allow), event, acc)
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

  defp collect_attached(worker, session, timeout, allow) do
    monitor_ref = Process.monitor(worker)

    try do
      send(worker, :start)
      collect_loop(worker, monitor_ref, timeout, [], allow, session)
    after
      # Owns this monitor. collect_loop may already have consumed its
      # DOWN, or an exception may have left it pending. Flush first,
      # then a fresh monitor→kill→await.
      Process.demonitor(monitor_ref, [:flush])
      terminate_and_await_down(worker)
    end
  end

  defp attach_and_collect(worker, session, timeout, allow) do
    try do
      coord(fn ->
        1 = :trace.process(session, worker, true, [:call, :arity])
      end)

      collect_attached(worker, session, timeout, allow)
    after
      terminate_and_await_down(worker)
    end
  end

  defp terminate_and_await_down(worker) when is_pid(worker) do
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    await_down(worker, ref)
  end

  defp await_down(worker, ref) do
    receive do
      {:DOWN, ^ref, :process, ^worker, _} -> :ok
    after
      5_000 ->
        raise "worker #{inspect(worker)} did not confirm DOWN after kill"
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

  defp arm_pattern(session, mod) when is_atom(mod) do
    :trace.function(session, {mod, :_, :_}, true, [])
  end

  defp arm_pattern(session, {m, f, a}) when is_atom(m) and is_atom(f) do
    :trace.function(session, {m, f, a}, true, [])
  end

  # ── Collection loop ───────────────────────────────────────────────────────

  defp collect_loop(worker, monitor_ref, timeout, trace_acc, allow, session) do
    deadline = compute_deadline(timeout)
    do_collect(worker, monitor_ref, deadline, trace_acc, allow, session)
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
  defp do_collect(worker, monitor_ref, deadline, trace_acc, allow, session) do
    remaining = remaining_ms(deadline)

    receive do
      {:trace, ^worker, :call, mfa} ->
        do_collect(worker, monitor_ref, deadline, [{:call, mfa} | trace_acc], allow, session)

      {:trace, ^worker, :return_to, _} ->
        do_collect(worker, monitor_ref, deadline, trace_acc, allow, session)

      {:DOWN, ^monitor_ref, :process, ^worker, reason} ->
        # Flush in-flight trace messages from the BEAM's per-session buffer
        # before reading our mailbox. Trace messages and the :DOWN signal
        # travel through different paths; without a flush, late traces are
        # lost. The coordinator owns the API call; the wait happens here
        # in the caller's mailbox.
        case flush_trace(session, worker) do
          :ok ->
            final_trace = drain_trace(worker, trace_acc)
            finalize_down(reason, Enum.reverse(final_trace), allow)

          :timeout ->
            # Codex review #22 (2026-05-08): flush sync didn't
            # confirm. The trace we have is partial — we don't
            # know which messages haven't been delivered. Return
            # an explicit indeterminate verdict rather than
            # masquerading the partial trace as a clean `{:ok, _}`
            # or as an impurity verdict. Callers (`assert_pure_turn`)
            # treat this as a failure.
            final_trace = drain_trace(worker, trace_acc)
            {:resource_exhausted, :trace_sync_timeout, Enum.reverse(final_trace)}
        end
    after
      remaining ->
        Process.exit(worker, :kill)
        await_down(worker, monitor_ref)

        _ = flush_trace(session, worker)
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
         allow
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
  defp finalize_down(:killed, trace, _allow),
    do: {:resource_exhausted, :heap, trace}

  # Shouldn't happen on supported releases — kept as a safety net for
  # any historical OTP that produced this shape. If we get here on a
  # current release, the worker died for a reason we did not expect;
  # propagate it so the failure is visible rather than masked.
  defp finalize_down(reason, _trace, _allow), do: exit(reason)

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
