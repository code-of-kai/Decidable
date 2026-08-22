defmodule Crank.PurityTrace.Session do
  @moduledoc false

  # Private trace engine. One OTP :trace session per nonempty sequence,
  # fresh paused worker per event. Public PurityTrace delegates here.

  alias Crank.Check.Blacklist
  alias Crank.Errors
  alias Crank.PurityTrace.Coordinator

  @default_timeout 1_000
  @default_max_heap_size_bytes 10_000_000
  @flush_timeout_ms 5_000
  @cache_key {__MODULE__, :expanded_prefix_targets}

  @type acc_list :: [term()]
  @type event :: term()
  @type trace_event :: {:call, {module(), atom(), arity()}}

  @type reduce_result ::
          {:ok, acc_list(), [trace_event()]}
          | {:impurity, [Crank.Errors.Violation.t()], acc_list(), [trace_event()], event()}
          | {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, acc_list(),
             [trace_event()], event()}

  @spec trace_one((-> term()), keyword()) :: Crank.PurityTrace.result()
  def trace_one(fun, opts) when is_function(fun, 0) do
    case trace_reduce(:__trace_one__, [:__run__], fn _, :__run__ -> fun.() end, opts) do
      {:ok, [:__trace_one__, result], trace} ->
        {:ok, result, trace}

      {:impurity, violations, _accs, trace, _} ->
        {:impurity, violations, trace}

      {:resource_exhausted, kind, _accs, trace, _} ->
        {:resource_exhausted, kind, trace}
    end
  end

  @spec trace_reduce(term(), [event()], (term(), event() -> term()), keyword()) ::
          reduce_result()
  def trace_reduce(initial, events, step, opts)
      when is_list(events) and is_function(step, 2) do
    allow = Keyword.get(opts, :allow, [])
    validate_allow!(allow)

    case events do
      [] ->
        {:ok, [initial], []}

      _ ->
        run_sequence(initial, events, step, opts, allow)
    end
  end

  @spec static_targets() :: [Crank.PurityTrace.forbidden_target()]
  def static_targets do
    [
      {DateTime, :utc_now, :_},
      {Date, :utc_today, :_},
      {Time, :utc_now, :_},
      {NaiveDateTime, :utc_now, :_},
      :rand,
      :random,
      {System, :os_time, :_},
      {System, :system_time, :_},
      {System, :monotonic_time, :_},
      {:erlang, :system_time, :_},
      {:erlang, :monotonic_time, :_},
      {:erlang, :unique_integer, :_},
      {Process, :put, :_},
      {Process, :get, :_},
      {Process, :delete, :_},
      :ets,
      :persistent_term,
      :atomics,
      :counters,
      {Application, :get_env, :_},
      {Application, :fetch_env, :_},
      {Application, :fetch_env!, :_},
      :os,
      File,
      :file,
      {Code, :eval_string, :_},
      {Code, :eval_quoted, :_},
      {Code, :compile_string, :_},
      {String, :to_atom, :_},
      {:erlang, :list_to_atom, :_},
      {:erlang, :binary_to_atom, :_},
      {Kernel, :make_ref, 0},
      {:erlang, :make_ref, 0}
    ] ++ Blacklist.runtime_module_targets()
  end

  @spec prefix_targets() :: [module()]
  def prefix_targets do
    loaded = :code.all_loaded()
    count = length(loaded)

    case :persistent_term.get(@cache_key, :miss) do
      {^count, cached} ->
        cached

      _ ->
        targets = compute_prefix_targets(loaded)
        :persistent_term.put(@cache_key, {count, targets})
        targets
    end
  end

  defp run_sequence(initial, events, step, opts, allow) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_heap_bytes = Keyword.get(opts, :max_heap_size, @default_max_heap_size_bytes)
    check_atom_table = Keyword.get(opts, :atom_table_check, false)
    heap_words = div(max_heap_bytes, :erlang.system_info(:wordsize))

    {fixed, refresh_prefixes?} =
      case Keyword.fetch(opts, :forbidden_modules) do
        {:ok, list} -> {list, false}
        :error -> {static_targets(), true}
      end

    Enum.each(fixed, &preload_target/1)
    prefixes0 = if refresh_prefixes?, do: prefix_targets(), else: []
    Enum.each(prefixes0, &preload_target/1)

    tracer = self()

    session =
      Coordinator.exec(fn ->
        s = :trace.session_create(:crank_purity_trace, tracer, [])
        Enum.each(fixed, &arm_pattern(s, &1))

        if refresh_prefixes? do
          Enum.each(prefixes0, &arm_pattern(s, &1))
        end

        s
      end)

    try do
      reduce_events(
        events,
        [initial],
        step,
        session,
        timeout,
        heap_words,
        check_atom_table,
        allow,
        refresh_prefixes?
      )
    after
      _ =
        Coordinator.exec(fn ->
          :trace.session_destroy(session)
        end)
    end
  end

  defp reduce_events([], accs, _step, _session, _timeout, _heap, _atom, _allow, _refresh) do
    {:ok, Enum.reverse(accs), []}
  end

  defp reduce_events(
         [event | rest],
         [last | _] = accs,
         step,
         session,
         timeout,
         heap_words,
         check_atom_table,
         allow,
         refresh_prefixes?
       ) do
    emit_allow_telemetry(allow)

    prefixes =
      if refresh_prefixes? do
        ts = prefix_targets()
        Enum.each(ts, &preload_target/1)
        ts
      else
        []
      end

    fun = fn -> step.(last, event) end
    worker = spawn_paused_worker(fun, heap_words, check_atom_table)

    Coordinator.exec(fn ->
      if refresh_prefixes? do
        Enum.each(prefixes, &arm_pattern(session, &1))
      end

      :trace.process(session, worker, true, [:call, :arity])
    end)

    monitor_ref = Process.monitor(worker)
    send(worker, :start)

    case collect_loop(worker, monitor_ref, timeout, [], allow, session) do
      {:ok, next, trace} ->
        if rest == [] do
          {:ok, Enum.reverse([next | accs]), trace}
        else
          reduce_events(
            rest,
            [next | accs],
            step,
            session,
            timeout,
            heap_words,
            check_atom_table,
            allow,
            refresh_prefixes?
          )
        end

      {:impurity, violations, trace} ->
        {:impurity, violations, Enum.reverse(accs), trace, event}

      {:resource_exhausted, kind, trace} ->
        {:resource_exhausted, kind, Enum.reverse(accs), trace, event}
    end
  end

  defp compute_prefix_targets(loaded) do
    elixir_prefixes = Enum.map(Blacklist.runtime_prefix_targets(), &"Elixir.#{&1}")

    for {mod, _} <- loaded,
        mod_str = Atom.to_string(mod),
        Enum.any?(elixir_prefixes, fn p ->
          mod_str == p or String.starts_with?(mod_str, "#{p}.")
        end),
        uniq: true,
        do: mod
  end

  defp spawn_paused_worker(fun, heap_words, check_atom_table) do
    spawn(fn ->
      Process.flag(:max_heap_size, %{size: heap_words, kill: true})

      receive do
        :start -> :ok
      end

      :erlang.yield()

      dict_before = MapSet.new(Process.get_keys())

      atom_before =
        if check_atom_table, do: :erlang.system_info(:atom_count), else: 0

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

      exit({:crank_trace_result, captured, dict_before, dict_after, atom_before, atom_after})
    end)
  end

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

  defp collect_loop(worker, monitor_ref, timeout, trace_acc, allow, session) do
    deadline = compute_deadline(timeout)
    do_collect(worker, monitor_ref, deadline, trace_acc, allow, session)
  end

  defp compute_deadline(:infinity), do: :infinity

  defp compute_deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: monotonic_ms() + timeout

  defp do_collect(worker, monitor_ref, deadline, trace_acc, allow, session) do
    remaining = remaining_ms(deadline)

    receive do
      {:trace, ^worker, :call, mfa} ->
        do_collect(worker, monitor_ref, deadline, [{:call, mfa} | trace_acc], allow, session)

      {:trace, ^worker, :return_to, _} ->
        do_collect(worker, monitor_ref, deadline, trace_acc, allow, session)

      {:DOWN, ^monitor_ref, :process, ^worker, reason} ->
        case flush_trace(session, worker) do
          :ok ->
            final_trace = drain_trace(worker, trace_acc)
            finalize_down(reason, Enum.reverse(final_trace), allow)

          :timeout ->
            final_trace = drain_trace(worker, trace_acc)
            {:resource_exhausted, :trace_sync_timeout, Enum.reverse(final_trace)}
        end
    after
      remaining ->
        Process.exit(worker, :kill)

        receive do
          {:DOWN, ^monitor_ref, :process, ^worker, _} -> :ok
        after
          200 -> :ok
        end

        _ = flush_trace(session, worker)
        final_trace = drain_trace(worker, trace_acc)
        {:resource_exhausted, :timeout, Enum.reverse(final_trace)}
    end
  end

  defp remaining_ms(:infinity), do: :infinity
  defp remaining_ms(deadline), do: max(deadline - monotonic_ms(), 0)

  defp monotonic_ms, do: :erlang.monotonic_time(:millisecond)

  defp flush_trace(session, worker) do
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

  defp finalize_down(
         {:crank_trace_result, captured, dict_before, dict_after, atom_before, atom_after},
         trace,
         allow
       ) do
    case captured do
      {:ok, result} ->
        finalize_ok(result, trace, allow, dict_before, dict_after, atom_before, atom_after)

      {:raised, kind, reason, stacktrace} ->
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp finalize_down(:killed, trace, _allow),
    do: {:resource_exhausted, :heap, trace}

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
