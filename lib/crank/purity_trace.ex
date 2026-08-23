defmodule Crank.PurityTrace.Coordinator do
  @moduledoc false

  # Serialises every `:trace.*` API call through one process.
  #
  # OTP 27–28's trace API is not thread-safe across concurrent callers:
  # parallel `:trace.session_create/3`, `:trace.function/4`,
  # `:trace.process/4`, and `:trace.session_destroy/1` invocations cause
  # the BEAM to silently drop trace events even though the patterns and
  # process flags appear to be set correctly. Empirically, 100 parallel
  # trace_pure/2 calls without coordination lose ~30% of trace events.
  # Funnelling every API call through this GenServer's serial inbox brings
  # the loss rate to 0%.
  #
  # Lifecycle is three typed calls at :infinity: open, replace, close.
  # open/replace are owner-only; the production owner is Guardian. close is
  # the tracer's sole barrier (Guardian may close only on caller DOWN). One guardian owns at most
  # one entry. The strong `:trace` session handle lives only in a private,
  # unnamed ETS table owned by a linked raw Vault process keyed by op_ref —
  # never in OTP system state, replies, process dictionaries, Guardian,
  # Session, or telemetry. Vault is the sole owner and user of handles for
  # Crank-created PurityTrace sessions; `exec/2` may serialise operations on
  # independently owned sessions without crossing this boundary.
  # Coordinator monitors each worker and begins a non-blocking delivered
  # attestation on its exact DOWN. Guardian can replace only a generation
  # whose attestation completed. Arm/attach after session_create commits a
  # release with the sanitized original error before cleanup. One release
  # transition kills the current worker, waits for DOWN, then destroys:
  # true drops and replies; false drops with
  # {:error, :session_already_gone}; a caught destroy keeps :retry_wait
  # with one timer. Hard Coordinator death takes the linked Vault (and the
  # last strong handle) down with it. exec/2 keeps its 30s default and is
  # refused while owned.

  use GenServer

  alias Crank.PurityTrace.Vault

  @name __MODULE__
  @call_timeout :infinity

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @doc false
  # Started on FIRST USE, not booted with the application.
  #
  # Purity tracing is a test-time facility: `Crank.Server`'s runtime path uses
  # only `Crank.TaskSupervisor` and never touches this process. A library has no
  # business booting a process in every consumer's release that its own runtime
  # never uses — that is a cost and an audit burden imposed on people who will
  # never call `trace_pure/2`.
  #
  # Once started it is an ordinary supervised child of `Crank.Supervisor`,
  # restarted on crash like any other, so nothing about its runtime behaviour
  # changes; only the moment it appears does.
  @spec ensure_started() :: {:ok, pid()} | {:error, term()}
  def ensure_started do
    case Process.whereis(@name) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> start_under_supervisor()
    end
  end

  defp start_under_supervisor do
    case Supervisor.start_child(Crank.Supervisor, __MODULE__) do
      {:ok, pid} ->
        {:ok, pid}

      # Another caller won the race between the whereis and the start.
      {:error, {:already_started, pid}} ->
        {:ok, pid}

      # The spec is known to the supervisor but the child is stopped.
      {:error, :already_present} ->
        restart_present_child()

      {:error, reason} ->
        {:error, reason}
    end
  catch
    # `Crank.Supervisor` is absent: the :crank application is not started.
    :exit, {:noproc, _} -> {:error, :crank_not_started}
    :exit, {:shutdown, _} -> {:error, :crank_not_started}
  end

  defp restart_present_child do
    case Supervisor.restart_child(Crank.Supervisor, __MODULE__) do
      {:ok, pid} when is_pid(pid) ->
        {:ok, pid}

      {:ok, pid, _info} when is_pid(pid) ->
        {:ok, pid}

      {:error, :running} ->
        case Process.whereis(@name) do
          pid when is_pid(pid) -> {:ok, pid}
          nil -> {:error, :restart_race}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Execute `fun` serially with respect to all other coordinator calls."
  @spec exec((-> term()), timeout()) :: term()
  def exec(fun, timeout \\ 30_000) when is_function(fun, 0) do
    case GenServer.call(@name, {:exec, fun}, timeout) do
      {:exec_ok, result} ->
        result

      :exec_busy ->
        raise ArgumentError, "Coordinator.exec/2 refused while a ledger entry is owned"

      {:exec_raise, kind, reason, stack} ->
        :erlang.raise(kind, reason, stack)
    end
  end

  @spec open(pid(), reference(), pid(), pid(), [term()], pid(), reference()) ::
          {:ok, pos_integer()}
          | {:raise, atom(), term(), list()}
          | {:error, term()}
  def open(coordinator, op_ref, guardian, tracer, forbidden, worker, result_ref)
      when is_pid(coordinator) and is_reference(op_ref) and is_pid(guardian) and is_pid(tracer) and
             is_pid(worker) and is_reference(result_ref) do
    GenServer.call(
      coordinator,
      {:open, op_ref, guardian, tracer, forbidden, worker, result_ref},
      @call_timeout
    )
  end

  @spec replace(pid(), reference(), pid(), pos_integer(), pid(), pid(), reference()) ::
          {:ok, pos_integer()} | {:raise, atom(), term(), list()} | {:error, term()}
  def replace(coordinator, op_ref, guardian, generation, prev_worker, next_worker, result_ref)
      when is_pid(coordinator) and is_reference(op_ref) and is_pid(guardian) and
             is_integer(generation) and generation >= 1 and is_pid(prev_worker) and
             is_pid(next_worker) and is_reference(result_ref) do
    GenServer.call(
      coordinator,
      {:replace, op_ref, guardian, generation, prev_worker, next_worker, result_ref},
      @call_timeout
    )
  end

  @spec close(pid(), reference(), pid()) :: :ok | {:error, term()}
  def close(coordinator, op_ref, guardian)
      when is_pid(coordinator) and is_reference(op_ref) and is_pid(guardian) do
    GenServer.call(coordinator, {:close, op_ref, guardian}, @call_timeout)
  end

  @impl true
  def init(opts) do
    {:ok, vault} = Vault.start_link()

    {:ok,
     %{
       ops: %{},
       by_guardian: %{},
       monitors: %{},
       attestations: %{},
       vault: vault,
       destroy_failures_remaining: Keyword.get(opts, :destroy_failures_remaining, 0),
       delivery_mode: Keyword.get(opts, :delivery_mode, :native),
       flush_timeout_ms: Keyword.get(opts, :flush_timeout_ms, 5_000)
     }}
  end

  @impl true
  def handle_call({:exec, fun}, _from, state) do
    if ledger_occupied?(state) do
      {:reply, :exec_busy, state}
    else
      try do
        {:reply, {:exec_ok, fun.()}, state}
      catch
        kind, reason ->
          {:reply, {:exec_raise, kind, reason, __STACKTRACE__}, state}
      end
    end
  end

  def handle_call({:open, op_ref, guardian, tracer, forbidden, worker, result_ref}, from, state) do
    cond do
      not is_reference(result_ref) ->
        {:reply, {:error, :invalid_result_ref}, state}

      valid_open_request?(op_ref, guardian, tracer, forbidden, worker) ->
        handle_valid_open(state, op_ref, guardian, tracer, forbidden, worker, result_ref, from)

      true ->
        {:reply, {:error, :invalid_request}, state}
    end
  end

  def handle_call({:open, _op_ref, _guardian, _tracer, _forbidden, _worker}, _from, state),
    do: {:reply, {:error, :result_ref_required}, state}

  def handle_call(
        {:replace, op_ref, guardian, generation, prev_worker, next_worker, result_ref},
        from,
        state
      ) do
    cond do
      not is_reference(result_ref) ->
        {:reply, {:error, :invalid_result_ref}, state}

      valid_replace_request?(op_ref, guardian, generation, prev_worker, next_worker) ->
        handle_valid_replace(
          state,
          op_ref,
          guardian,
          generation,
          prev_worker,
          next_worker,
          result_ref,
          from
        )

      true ->
        {:reply, {:error, :invalid_request}, state}
    end
  end

  def handle_call(
        {:replace, _op_ref, _guardian, _generation, _prev_worker, _next_worker},
        _from,
        state
      ),
      do: {:reply, {:error, :result_ref_required}, state}

  def handle_call({:close, op_ref, guardian}, from, state) do
    {from_pid, _} = from

    case Map.get(state.ops, op_ref) do
      nil ->
        if Map.get(state.by_guardian, guardian) do
          {:reply, {:error, :wrong_ref}, state}
        else
          {:reply, :ok, state}
        end

      %{guardian: ^guardian, tracer: tracer} = entry ->
        cond do
          from_pid not in [guardian, tracer] ->
            {:reply, {:error, :not_owner}, state}

          entry.phase in [:releasing_wait_worker, :releasing, :retry_wait] ->
            entry = %{entry | waiters: [{from, :ok} | entry.waiters]}
            {:noreply, put_entry(state, op_ref, entry)}

          true ->
            begin_release(state, op_ref, entry, {from, :ok})
        end

      _other ->
        {:reply, {:error, :wrong_guardian}, state}
    end
  end

  defp replace_owned(
         state,
         op_ref,
         guardian,
         generation,
         prev_worker,
         next_worker,
         result_ref,
         from
       ) do
    case Map.get(state.ops, op_ref) do
      %{
        guardian: ^guardian,
        generation: ^generation,
        worker: ^prev_worker,
        phase: :retired
      } = entry ->
        replace_retired(state, op_ref, entry, next_worker, generation, result_ref, from)

      %{guardian: ^guardian, generation: ^generation, worker: ^prev_worker} ->
        {:reply, {:error, :not_retired}, state}

      nil ->
        {:reply, {:error, :no_op}, state}

      _other ->
        {:reply, {:error, :stale_generation}, state}
    end
  end

  defp replace_retired(state, op_ref, entry, next_worker, generation, result_ref, from) do
    worker_mon = Process.monitor(next_worker)

    case Vault.replace(
           state.vault,
           op_ref,
           generation,
           entry.worker,
           next_worker,
           result_ref
         ) do
      :ok ->
        next_gen = generation + 1

        next = %{
          entry
          | generation: next_gen,
            worker: next_worker,
            worker_mon: worker_mon,
            attestation_ref: result_ref,
            phase: :running
        }

        {:reply, {:ok, next_gen}, put_entry(state, op_ref, next)}

      {:failed, failure} ->
        next = %{
          entry
          | worker: next_worker,
            worker_mon: worker_mon,
            phase: :releasing_wait_worker,
            waiters: [{from, failure} | entry.waiters]
        }

        Process.exit(next_worker, :kill)
        {:noreply, put_entry(state, op_ref, next)}
    end
  end

  @impl true
  def handle_info(
        {:DOWN, mon, :process, pid, _reason},
        %{vault: %{pid: pid, monitor: mon}} = state
      ) do
    {:stop, {:shutdown, :purity_trace_vault_down}, state}
  end

  def handle_info({:DOWN, mon, :process, pid, _reason}, state) do
    case Map.get(state.monitors, mon) do
      {:guardian, op_ref} ->
        guardian_down(state, op_ref, mon)

      {:worker, op_ref, generation, ^pid} ->
        worker_down(state, op_ref, generation, mon, pid)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:crank_purity_trace_vault_delivered, vault_pid, token, op_ref, generation, worker,
         result_ref, flush_ref},
        %{vault: %{pid: vault_pid, token: token}} = state
      ) do
    complete_attestation(
      state,
      op_ref,
      generation,
      worker,
      result_ref,
      flush_ref
    )
  end

  def handle_info({:trace_delivered, worker, flush_ref}, state)
      when state.delivery_mode != :native do
    with {op_ref, generation, ^worker} <- Map.get(state.attestations, flush_ref),
         %{
           generation: ^generation,
           worker: ^worker,
           phase: {:attesting, ^flush_ref, timer_ref}
         } = entry <- Map.get(state.ops, op_ref) do
      confirm_manual_attestation(
        state,
        op_ref,
        generation,
        worker,
        flush_ref,
        timer_ref,
        entry
      )
    else
      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:trace_delivered, _worker, _flush_ref}, state), do: {:noreply, state}

  def handle_info({:attestation_timeout, flush_ref}, state) do
    case Map.get(state.attestations, flush_ref) do
      {op_ref, generation, worker} ->
        case Map.get(state.ops, op_ref) do
          %{generation: ^generation, worker: ^worker, phase: {:attesting, ^flush_ref, _}} =
              entry ->
            :ok = Vault.cancel_delivery(state.vault, flush_ref)
            notify_attestation(entry, op_ref, :timeout)

            state = %{
              state
              | attestations: Map.delete(state.attestations, flush_ref)
            }

            {:noreply, put_entry(state, op_ref, %{entry | phase: :attestation_timeout})}

          _ ->
            {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_release, op_ref, attempt}, state) do
    case Map.get(state.ops, op_ref) do
      %{phase: :retry_wait, retry: %{attempt: ^attempt}} = entry ->
        finish_release(state, op_ref, %{entry | phase: :releasing})

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp confirm_manual_attestation(
         state,
         op_ref,
         generation,
         worker,
         flush_ref,
         timer_ref,
         entry
       ) do
    case Vault.confirm_manual_delivery(
           state.vault,
           op_ref,
           generation,
           worker,
           entry.attestation_ref,
           flush_ref
         ) do
      :ok ->
        complete_attestation(
          state,
          op_ref,
          generation,
          worker,
          entry.attestation_ref,
          flush_ref
        )

      {:error, reason} ->
        _ = Process.cancel_timer(timer_ref)
        state = %{state | attestations: Map.delete(state.attestations, flush_ref)}
        attestation_failed(state, op_ref, entry, reason)
    end
  end

  defp complete_attestation(state, op_ref, generation, worker, result_ref, flush_ref) do
    case {Map.get(state.attestations, flush_ref), Map.get(state.ops, op_ref)} do
      {
        {^op_ref, ^generation, ^worker},
        %{
          generation: ^generation,
          worker: ^worker,
          attestation_ref: ^result_ref,
          phase: {:attesting, ^flush_ref, timer_ref}
        } = entry
      } ->
        _ = Process.cancel_timer(timer_ref)
        notify_attestation(entry, op_ref, :ok)

        state = %{
          state
          | attestations: Map.delete(state.attestations, flush_ref)
        }

        {:noreply, put_entry(state, op_ref, %{entry | phase: :retired})}

      _other ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(reason, state) do
    Enum.each(state.ops, fn {_op_ref, entry} ->
      if is_pid(entry.worker), do: Process.exit(entry.worker, :kill)
    end)

    unless vault_call_timeout?(reason), do: :ok = Vault.shutdown(state.vault)
    :ok
  end

  defp vault_call_timeout?({:shutdown, :purity_trace_vault_call_timeout}), do: true
  defp vault_call_timeout?(_reason), do: false

  defp valid_open_request?(op_ref, guardian, tracer, forbidden, worker) do
    is_reference(op_ref) and is_pid(guardian) and is_pid(tracer) and is_list(forbidden) and
      is_pid(worker)
  end

  defp handle_valid_open(
         state,
         op_ref,
         guardian,
         tracer,
         forbidden,
         worker,
         result_ref,
         from
       ) do
    {from_pid, _} = from

    cond do
      from_pid != guardian ->
        {:reply, {:error, :not_owner}, state}

      Map.has_key?(state.by_guardian, guardian) ->
        {:reply, {:error, :guardian_busy}, state}

      Map.has_key?(state.ops, op_ref) ->
        {:reply, {:error, :already_open}, state}

      true ->
        open_owned(state, op_ref, guardian, tracer, forbidden, worker, result_ref, from)
    end
  end

  defp open_owned(state, op_ref, guardian, tracer, forbidden, worker, result_ref, from) do
    guardian_mon = Process.monitor(guardian)

    context = %{
      guardian: guardian,
      tracer: tracer,
      worker: worker,
      guardian_mon: guardian_mon,
      from: from
    }

    case Vault.open(state.vault, op_ref, tracer, forbidden, worker, result_ref) do
      :ok ->
        worker_mon = Process.monitor(worker)

        entry = %{
          guardian: guardian,
          tracer: tracer,
          guardian_mon: guardian_mon,
          generation: 1,
          worker: worker,
          worker_mon: worker_mon,
          attestation_ref: result_ref,
          phase: :running,
          waiters: [],
          retry: nil
        }

        {:reply, {:ok, 1}, put_entry(state, op_ref, entry)}

      {:failed, ownership, failure} ->
        open_failed(state, op_ref, context, ownership, failure)
    end
  end

  defp valid_replace_request?(op_ref, guardian, generation, prev_worker, next_worker) do
    is_reference(op_ref) and is_pid(guardian) and is_integer(generation) and generation >= 1 and
      is_pid(prev_worker) and is_pid(next_worker)
  end

  defp handle_valid_replace(
         state,
         op_ref,
         guardian,
         generation,
         prev_worker,
         next_worker,
         result_ref,
         {from_pid, _} = from
       ) do
    cond do
      from_pid != guardian ->
        {:reply, {:error, :not_owner}, state}

      Map.get(state.by_guardian, guardian) != op_ref ->
        {:reply, {:error, :wrong_ref}, state}

      true ->
        replace_owned(
          state,
          op_ref,
          guardian,
          generation,
          prev_worker,
          next_worker,
          result_ref,
          from
        )
    end
  end

  defp ledger_occupied?(state), do: state.ops != %{}

  defp put_entry(state, op_ref, entry) do
    monitors = maybe_put_monitor(state.monitors, entry.guardian_mon, {:guardian, op_ref})

    monitors =
      maybe_put_monitor(
        monitors,
        entry.worker_mon,
        {:worker, op_ref, entry.generation, entry.worker}
      )

    %{
      state
      | ops: Map.put(state.ops, op_ref, entry),
        by_guardian: Map.put(state.by_guardian, entry.guardian, op_ref),
        monitors: monitors
    }
  end

  defp drop_entry(state, op_ref, entry) do
    demonitor(entry.guardian_mon)
    demonitor(entry.worker_mon)

    attestations =
      Map.reject(state.attestations, fn {_flush_ref, {attestation_op_ref, _, _}} ->
        attestation_op_ref == op_ref
      end)

    %{
      state
      | ops: Map.delete(state.ops, op_ref),
        by_guardian: Map.delete(state.by_guardian, entry.guardian),
        attestations: attestations,
        monitors:
          state.monitors
          |> maybe_delete_monitor(entry.guardian_mon)
          |> maybe_delete_monitor(entry.worker_mon)
    }
  end

  defp maybe_put_monitor(monitors, ref, value) when is_reference(ref),
    do: Map.put(monitors, ref, value)

  defp maybe_put_monitor(monitors, _ref, _value), do: monitors

  defp maybe_delete_monitor(monitors, ref) when is_reference(ref), do: Map.delete(monitors, ref)
  defp maybe_delete_monitor(monitors, _ref), do: monitors

  defp demonitor(ref) when is_reference(ref), do: Process.demonitor(ref, [:flush])
  defp demonitor(_ref), do: false

  defp reply_waiters(waiters, :destroyed) do
    Enum.each(List.wrap(waiters), fn
      {from, :ok} ->
        GenServer.reply(from, :ok)

      {from, {:raise, kind, reason, stack}} ->
        GenServer.reply(from, {:raise, kind, reason, stack})
    end)
  end

  defp reply_waiters(waiters, error) when is_atom(error) do
    Enum.each(List.wrap(waiters), fn {from, _} ->
      GenServer.reply(from, {:error, error})
    end)
  end

  defp cancel_retry(%{retry: %{ref: tref}}) when is_reference(tref) do
    _ = Process.cancel_timer(tref)
    :ok
  end

  defp cancel_retry(_entry), do: :ok

  defp retry_attempt(%{retry: %{attempt: n}}) when is_integer(n), do: n
  defp retry_attempt(_entry), do: 0

  @retry_cap_ms 250
  defp retry_delay(attempt) when is_integer(attempt) and attempt >= 0 do
    min(@retry_cap_ms, 10 * :erlang.bsl(1, min(attempt, 5)))
  end

  defp guardian_down(state, op_ref, mon) do
    state = %{state | monitors: Map.delete(state.monitors, mon)}

    case Map.get(state.ops, op_ref) do
      nil ->
        {:noreply, state}

      entry ->
        entry = %{entry | guardian_mon: nil}

        if entry.phase in [:releasing_wait_worker, :releasing, :retry_wait] do
          {:noreply, put_entry(state, op_ref, entry)}
        else
          begin_release(state, op_ref, entry, nil)
        end
    end
  end

  defp worker_down(state, op_ref, generation, mon, worker) do
    state = %{state | monitors: Map.delete(state.monitors, mon)}

    case Map.get(state.ops, op_ref) do
      %{generation: ^generation, worker: ^worker, worker_mon: ^mon} = entry ->
        entry = %{entry | worker_mon: nil}

        case entry.phase do
          :running -> start_attestation(state, op_ref, entry)
          :releasing_wait_worker -> finish_release(state, op_ref, %{entry | phase: :releasing})
          _ -> {:noreply, put_entry(state, op_ref, entry)}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp begin_release(state, op_ref, entry, waiter) do
    entry =
      if waiter == nil do
        entry
      else
        %{entry | waiters: [waiter | entry.waiters]}
      end

    {state, entry} = cancel_attestation(state, entry)

    if is_reference(entry.worker_mon) do
      Process.exit(entry.worker, :kill)
      {:noreply, put_entry(state, op_ref, %{entry | phase: :releasing_wait_worker})}
    else
      finish_release(state, op_ref, %{entry | phase: :releasing})
    end
  end

  defp cancel_attestation(state, %{phase: {:attesting, flush_ref, timer_ref}} = entry) do
    _ = Process.cancel_timer(timer_ref)
    :ok = Vault.cancel_delivery(state.vault, flush_ref)
    {%{state | attestations: Map.delete(state.attestations, flush_ref)}, entry}
  end

  defp cancel_attestation(state, entry), do: {state, entry}

  defp start_attestation(state, op_ref, entry) do
    case Vault.begin_delivery(
           state.vault,
           op_ref,
           entry.generation,
           entry.worker,
           entry.attestation_ref,
           state.delivery_mode
         ) do
      {:ok, flush_ref} when is_reference(flush_ref) ->
        timer_ref =
          Process.send_after(
            self(),
            {:attestation_timeout, flush_ref},
            state.flush_timeout_ms
          )

        next = %{entry | phase: {:attesting, flush_ref, timer_ref}}

        {:noreply,
         %{
           put_entry(state, op_ref, next)
           | attestations:
               Map.put(state.attestations, flush_ref, {
                 op_ref,
                 entry.generation,
                 entry.worker
               })
         }}

      {:error, reason} ->
        attestation_failed(state, op_ref, entry, reason)
    end
  end

  defp attestation_failed(state, op_ref, entry, reason) do
    notify_attestation(entry, op_ref, {:error, reason})
    {:noreply, put_entry(state, op_ref, %{entry | phase: {:attestation_failed, reason}})}
  end

  defp notify_attestation(entry, op_ref, outcome) do
    send(
      entry.guardian,
      {:crank_purity_trace_attestation, self(), op_ref, entry.generation, entry.worker,
       entry.attestation_ref, outcome}
    )
  end

  defp open_failed(state, op_ref, context, ownership, failure) do
    case ownership do
      :unowned ->
        Process.demonitor(context.guardian_mon, [:flush])
        {:reply, failure, state}

      :owned ->
        worker_mon = Process.monitor(context.worker)

        entry = %{
          guardian: context.guardian,
          tracer: context.tracer,
          guardian_mon: context.guardian_mon,
          generation: 1,
          worker: context.worker,
          worker_mon: worker_mon,
          attestation_ref: nil,
          phase: :releasing_wait_worker,
          waiters: [{context.from, failure}],
          retry: nil
        }

        Process.exit(context.worker, :kill)
        {:noreply, put_entry(state, op_ref, entry)}
    end
  end

  defp finish_release(state, op_ref, entry) do
    {outcome, state} = vault_destroy(state, op_ref)

    case outcome do
      :destroyed ->
        cancel_retry(entry)
        reply_waiters(entry.waiters, :destroyed)
        {:noreply, drop_entry(state, op_ref, entry)}

      :already_gone ->
        cancel_retry(entry)
        reply_waiters(entry.waiters, :session_already_gone)
        {:noreply, drop_entry(state, op_ref, entry)}

      :missing ->
        cancel_retry(entry)
        reply_waiters(entry.waiters, :session_vault_missing)
        {:noreply, drop_entry(state, op_ref, entry)}

      :failed ->
        attempt = retry_attempt(entry)
        delay = retry_delay(attempt)
        tref = Process.send_after(self(), {:retry_release, op_ref, attempt + 1}, delay)

        next = %{
          entry
          | phase: :retry_wait,
            retry: %{ref: tref, attempt: attempt + 1}
        }

        {:noreply, put_entry(state, op_ref, next)}
    end
  end

  defp vault_destroy(state, op_ref) do
    if state.destroy_failures_remaining > 0 do
      {:failed, %{state | destroy_failures_remaining: state.destroy_failures_remaining - 1}}
    else
      vault_destroy_now(state, op_ref)
    end
  end

  defp vault_destroy_now(state, op_ref) do
    {Vault.destroy(state.vault, op_ref), state}
  end
end

defmodule Crank.PurityTrace do
  @moduledoc """
  Runs a function under an isolated OTP 27+ trace session and reports any
  impure calls observed during its execution.

  Unlike the static call-site checks (`Crank.Check.TurnPurity`,
  `Crank.Check.CompileTime`), this module catches configured,
  runtime-call-traceable **transitive** impurity on the exact worker's call
  stack: a `turn/3` clause that delegates to a helper which itself calls a
  forbidden function (e.g. `:rand.uniform/0`, `Repo.insert!/1`,
  `:ets.lookup/2`). Static checks cannot follow user helpers; runtime tracing
  can. Calls made only by child processes are outside this trace session;
  static checks remain responsible for spawn sites.

  ## Usage

      iex> Crank.PurityTrace.trace_pure(fn -> 1 + 1 end)
      {:ok, 2, []}

      iex> {:impurity, [v], _trace} =
      ...>   Crank.PurityTrace.trace_pure(fn -> :rand.uniform() end)
      iex> v.code
      "CRANK_PURITY_007"

  ## Synchronisation barrier

  Each call follows an ownership protocol that closes the attach, deadline,
  and delivery races for calls the BEAM exposes to call tracing:

  1. A per-call Guardian spawns a paused worker and a linked, monitored
     deadline sentinel. The worker cannot run `fun` yet.
  2. The Coordinator records the operation. Its private Vault creates the
     isolated `:trace` session and keeps the strong session handle out of OTP
     system callbacks and process dictionaries.
  3. The Vault arms protocol patterns and the configured forbidden targets,
     then attaches the session to the exact worker pid.
  4. The Guardian accepts setup only while the sentinel is still live. The
     caller receives generation-bound worker and attestation references.
  5. `start_current` arms the sentinel before sending the authenticated start
     message to the worker. A dead caller, Coordinator, or sentinel prevents
     admission and kills the generation.
  6. The worker reports its captured result directly to the caller. The
     Coordinator independently observes worker death and confirms trace
     delivery before attesting retirement to the Guardian.
  7. The Guardian combines the worker, delivery, and deadline evidence. A
     generation may be replaced only after that retirement is terminal.
  8. The outer `after` closes the ledger entry, destroys the session, and
     joins the Guardian. Ownership or cleanup failures fail closed.

  ## Options

    * `:timeout` — wall-clock limit per call; default `1_000`ms. On timeout
      the worker is killed (`Process.exit/2 :kill`) and the call returns
      `{:resource_exhausted, :timeout, partial_trace}`.
    * `:max_heap_size` — process heap cap **in bytes**; default `10_000_000`.
      Translated to BEAM words via `:erlang.system_info(:wordsize)` and set
      with `Process.flag(:max_heap_size, %{size: words, kill: true})`. Heap
      kills surface as `{:resource_exhausted, :heap, partial_trace}`.
    * `:forbidden_modules` — overrides the default trace-pattern list.
      Each entry is either a module atom (arms every call-traceable function
      in that module) or a `{Module, Function, Arity | :_}` tuple. Known
      `System`, `Process`, and `Kernel` wrappers are normalised to the MFA the
      VM actually emits. A custom exact target that is known to compile
      without a call event, or that matches no loaded function, raises before
      `fun` runs. Whole-module and wildcard targets still mean only their
      runtime-call-traceable surface; compiler-inlined functions are outside
      that promise. The default list (see `default_forbidden_targets/0`)
      covers stdlib non-determinism, ambient state, code evaluation,
      atom-table mutation, process communication, and `Logger`. For raw
      `:erlang.send/2`, the trace session masks only its authenticated
      result-transport message; callback sends remain observable. Because this
      is a complete override, it also disables the default canonical-prefix
      cold-module tracker.
    * `:additional_forbidden_modules` — adds required targets to the default
      list while retaining its session-scoped cold-module tracking. Added
      targets are strict: an entry that cannot be loaded or matches no
      runtime-observable function raises before `fun` runs. Do not provide
      this option together with `:forbidden_modules`.
    * `:allow` — programmatic suppression. Each entry is a 4-tuple
      `{Module | :_, Function | :_, Arity | :_, opts}` where `opts` must
      include a non-empty `:reason`. A match suppresses creation of its
      `CRANK_PURITY_007` violation but remains visible in the returned trace.
      Each active declaration emits `[:crank, :suppression]` telemetry with
      `layer: :c`; the event records scope activation, not a matched call. Exact
      standard-library wrapper aliases are normalised by the same rules as
      forbidden targets, so an allowed alias matches its emitted runtime MFA.
    * `:atom_table_check` — opt-in atom-count diff check; default `false`.
      Atom count is VM-global and unreliable under concurrent test runs;
      enable only for sequential property tests.

  ## Coverage boundary

  `PurityTrace` is a runtime diagnostic, not a purity or security sandbox.
  The Elixir compiler and BEAM can lower some BIF calls to instructions that
  emit no call-trace event. In compiled code this includes direct
  `:erlang.get/1`, `:erlang.apply/2..3`, and guard BIFs such as
  `:erlang.self/0`, `:erlang.node/0..1`, `:erlang.is_pid/1`, and
  `:erlang.length/1` on the supported OTP baseline. Crank rejects those as
  custom exact trace targets and its static checks reject the known source
  forms; runtime tracing cannot recover an event the VM did not emit.

  Consequently, an `{:ok, result, trace}` return means that no configured,
  runtime-observable target was seen on that tested path (and no enabled
  state-diff check fired). It is not proof that arbitrary code is pure. Use
  `Crank.Domain.Pure` static checks and Boundary topology checks together with
  property coverage; none of the three replaces the others.

  ## Returned shapes

      {:ok, result, trace_events}
      {:impurity, [%Crank.Errors.Violation{}, ...], partial_trace}
      {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, partial_trace}

  Trace events are normalised tuples of the form `{:call, {module, function,
  arity}}`. Order in the trace mirrors the order messages arrived but is
  scheduler-dependent; do not rely on it. The deduplicated set of MFAs is
  deterministic only under equivalent loaded-code and ambient runtime state,
  a deterministic `fun`, non-binding limits, and (when enabled) a sequential
  atom-table check. Trace order itself is scheduler-dependent.

  ## Why OTP 27+

  `:trace.session_create/3` and the surrounding session-scoped tracing API
  arrived in the new `:trace` module in OTP 27. Pre-27 trace patterns are
  VM-global and corrupt each other under parallel ExUnit; the session API
  is the reason the concurrency-stress test is achievable.
  `Crank.Application` enforces this baseline at boot via
  `CRANK_SETUP_002`.
  """

  alias Crank.Check.Blacklist
  alias Crank.PurityTrace.Session

  @typedoc "A trace target: a whole module, or an MFA (arity may be `:_`)."
  @type forbidden_target :: module() | {module(), atom(), arity_or_wildcard()}

  @typedoc "An arity, or `:_` to match any arity."
  @type arity_or_wildcard :: arity() | :_

  @typedoc "Normalised trace event collected from the worker."
  @type trace_event :: {:call, {module(), atom(), arity()}}

  @typedoc "Layer-C suppression entry; `:reason` is required and non-empty."
  @type allow_entry ::
          {module() | :_, atom() | :_, arity_or_wildcard(), [reason: String.t()]}

  @typedoc "What `trace_pure/2` returns."
  @type result ::
          {:ok, term(), [trace_event()]}
          | {:impurity, [Crank.Errors.Violation.t()], [trace_event()]}
          | {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, [trace_event()]}

  @doc """
  Runs `fun` under an isolated trace session and returns a structured verdict.

  See the moduledoc for the option list and the synchronisation protocol.
  """
  @spec trace_pure((-> term()), keyword()) :: result()
  def trace_pure(fun, opts \\ []) when is_function(fun, 0) do
    Session.trace(fun, opts)
  end

  # ── Default forbidden list (runtime tracing scope) ─────────────────────────

  @doc """
  Returns the default list of trace targets used when `:forbidden_modules`
  is not provided.

  The runtime list includes raw send, spawn, monitor, topology, timer, and
  process-addressing families. The session masks only the exact authenticated
  `:erlang.send/2` used to return the worker result, so callback sends remain
  observable without turning protocol traffic into a false positive.

  It omits compiled BIF forms such as
  `:erlang.get/1`, `:erlang.self/0`, and `:erlang.node/0..1` that do not emit
  call-trace events on the supported OTP baseline. Those are caught by the
  static checks (`CRANK_PURITY_004..006`) at compile time.

  Raw `:erlang.process_info/1..2` is omitted for a **different** reason, and the
  distinction matters because the two are easy to conflate. It does emit trace
  events — the runtime itself calls it while building stacktraces for `rescue`,
  `throw`, and caught exits, so arming the raw BIF would report a callback's own
  deterministic error handling as impurity. The default therefore traces the
  `Process.info/1..2` wrapper, which only user code calls, while the static
  blacklist covers the raw form at compile time. A test that genuinely wants
  that high-noise scope opts in:

      Crank.PurityTrace.trace_pure(fun,
        additional_forbidden_modules: [{:erlang, :process_info, :_}]
      )

  Application-named infrastructure modules (Repo, Ecto, HTTPoison, Tesla,
  Finch, Req, Swoosh, Bamboo, Mailer, Oban, etc.) are derived from
  `Crank.Check.Blacklist.runtime_module_targets/0` and merged into the
  default list, so the static and runtime layers agree on canonical
  infra names. Prefix matchers (e.g. `{:prefix, "Ecto"}` in the static
  blacklist) start with a `:code.all_loaded/0` snapshot. A session-scoped
  `:on_load` trace pattern plus a second loaded-module sweep closes the setup
  race and applies the prefix predicate to modules first loaded while `fun`
  runs. Thus canonical submodules such as `Ecto.Query`, `Ecto.Multi`, and
  `Swoosh.Mailer.*` are covered whether warm or cold on that path.

  User-aliased names (`MyApp.Repo`) are NOT covered by default — add them via
  `:additional_forbidden_modules` from the test that knows the application's
  surface, or rely on Boundary's topology check for that case. Reserve
  `:forbidden_modules` for an intentional complete replacement; it disables
  the default cold-prefix tracker.
  """
  @spec default_forbidden_targets() :: [forbidden_target()]
  def default_forbidden_targets do
    [
      # Time / date (CRANK_PURITY_004)
      {DateTime, :utc_now, :_},
      {Date, :utc_today, :_},
      {Time, :utc_now, :_},
      {NaiveDateTime, :utc_now, :_},

      # Randomness (CRANK_PURITY_004)
      :rand,
      :random,
      {:crypto, :strong_rand_bytes, 1},

      # System time / unique integers (CRANK_PURITY_004)
      {System, :os_time, :_},
      {System, :system_time, :_},
      {System, :monotonic_time, :_},
      {:erlang, :system_time, :_},
      {:erlang, :monotonic_time, :_},
      {:erlang, :time_offset, :_},
      {:erlang, :unique_integer, :_},
      {:timer, :tc, :_},

      # Process / ambient state (CRANK_PURITY_006)
      {Process, :get, 1},
      {Process, :get, 2},
      {:erlang, :put, 2},
      {:erlang, :get, 0},
      {:erlang, :get_keys, 0},
      {:erlang, :get_keys, 1},
      {:erlang, :erase, 0},
      {:erlang, :erase, 1},
      {Process, :info, :_},
      {:erlang, :group_leader, 0},
      {:erlang, :group_leader, 2},
      {:erlang, :is_process_alive, 1},
      {:erlang, :processes, 0},
      {:erlang, :registered, 0},
      {:erlang, :whereis, 1},
      {:erlang, :register, 2},
      {:erlang, :unregister, 1},
      {:erlang, :process_flag, 3},
      {Process, :set_label, :_},
      {:erlang, :system_info, 1},
      {:erlang, :memory, 0},
      {:erlang, :memory, 1},
      {:erlang, :statistics, 1},
      Node,
      {:erlang, :is_alive, :_},
      {:erlang, :nodes, :_},
      {:erlang, :get_cookie, :_},
      {:erlang, :set_cookie, :_},
      :ets,
      :persistent_term,
      :atomics,
      :counters,

      # Process communication (CRANK_PURITY_005). The Vault masks only the
      # exact authenticated result send used by the worker protocol.
      {:erlang, :send, :_},
      {:erlang, :send_after, :_},
      {:erlang, :start_timer, :_},
      {:erlang, :spawn, :_},
      {:erlang, :spawn_link, :_},
      {:erlang, :spawn_monitor, :_},
      {:erlang, :spawn_opt, :_},
      {:erlang, :monitor, :_},
      {:erlang, :demonitor, :_},
      {:erlang, :link, :_},
      {:erlang, :unlink, :_},
      {:erlang, :exit, 2},
      {:erlang, :read_timer, :_},
      {:erlang, :cancel_timer, :_},
      {:erlang, :alias, :_},
      {:erlang, :unalias, :_},
      {:erlang, :disconnect_node, :_},
      {:erlang, :monitor_node, :_},
      :net_kernel,
      :net_adm,
      {:timer, :apply_after, :_},
      {:timer, :apply_interval, :_},
      {:timer, :apply_repeatedly, :_},
      {:timer, :cancel, :_},
      {:timer, :exit_after, :_},
      {:timer, :kill_after, :_},
      {:timer, :send_after, :_},
      {:timer, :send_interval, :_},
      {:timer, :sleep, :_},
      {:timer, :start, :_},
      {:timer, :start_link, :_},
      {Process, :sleep, :_},
      {Process, :hibernate, :_},
      {GenServer, :cast, :_},
      {GenServer, :call, :_},
      {Task, :start, :_},
      {Task, :async, :_},

      # Configuration (CRANK_PURITY_006)
      {Application, :get_env, :_},
      {Application, :fetch_env, :_},
      {Application, :fetch_env!, :_},
      {:application, :set_env, :_},
      {:application, :unset_env, :_},

      # Filesystem / OS (CRANK_PURITY_006)
      :os,
      File,
      :file,
      Port,
      {:erlang, :open_port, :_},
      {:erlang, :port_command, :_},
      {:erlang, :port_connect, :_},
      {:erlang, :port_close, :_},
      {:erlang, :ports, :_},
      {:erlang, :port_info, :_},
      {:erlang, :port_call, :_},
      {:erlang, :port_control, :_},
      {:erlang, :port_get_data, :_},
      {:erlang, :port_set_data, :_},
      {IO, :binread, :_},
      {IO, :binstream, :_},
      {IO, :binwrite, :_},
      {IO, :each_binstream, :_},
      {IO, :each_stream, :_},
      {IO, :getn, :_},
      {IO, :gets, :_},
      {IO, :inspect, :_},
      {IO, :puts, :_},
      {IO, :read, :_},
      {IO, :stream, :_},
      {IO, :warn, :_},
      {IO, :warn_once, :_},
      {IO, :write, :_},
      :io,

      # Code evaluation (CRANK_PURITY_006)
      {Code, :eval_string, :_},
      {Code, :eval_quoted, :_},
      {Code, :compile_string, :_},

      # Atom-table mutation (CRANK_PURITY_006)
      {String, :to_atom, :_},
      {:erlang, :list_to_atom, :_},
      {:erlang, :binary_to_atom, :_}
    ] ++
      [
        # Identity reads (CRANK_PURITY_004) — make_ref only; self/0 and node/0
        # are routinely called by infrastructure so live in the static list only.
        {:erlang, :make_ref, 0}
      ] ++
      Blacklist.runtime_module_targets() ++
      expand_prefix_targets()
  end

  # Expand prefix matchers (e.g. `{:prefix, "Ecto"}` from the static
  # blacklist) into the set of currently-loaded submodules. The static
  # layer covers `Ecto.Query.from/2` via prefix string-match on AST
  # nodes; the runtime layer needs each loaded submodule registered as
  # its own trace target because `:trace.function/4` matches by
  # concrete module atom.
  #
  # We walk `:code.all_loaded/0` rather than scanning the file system or
  # auto-loading modules — the latter would execute arbitrary on-load code.
  # This is the initial warm-module set. Vault also arms a session-scoped
  # `:on_load` pattern and performs a second sweep, so a canonical-prefix
  # module loaded after this snapshot receives the same runtime predicate.
  #
  # Cached via `:persistent_term`, keyed by the exact ordered list of
  # currently-loaded module identities. The walk + filter is otherwise re-run on every
  # `trace_pure/2` call, which under parallel property tests on slow
  # CI runners (and combined with the Coordinator GenServer) was the
  # dominant cost driving ExUnit's 60s property-test timeout.
  # Exact identities matter: code can unload one module and load another
  # while preserving the count. A count-only key would then retain a stale
  # prefix expansion and silently miss the replacement module. If the VM
  # returns an unchanged set in a different order, the safe consequence is
  # only an extra recomputation.
  @cache_key {__MODULE__, :expanded_prefix_targets}

  @spec expand_prefix_targets() :: [module()]
  defp expand_prefix_targets do
    loaded = :code.all_loaded()
    modules = Enum.map(loaded, &elem(&1, 0))

    case :persistent_term.get(@cache_key, :miss) do
      {^modules, cached} ->
        cached

      _ ->
        targets = compute_prefix_targets(loaded)
        :persistent_term.put(@cache_key, {modules, targets})
        targets
    end
  end

  defp compute_prefix_targets(loaded) do
    for {mod, _} <- loaded,
        Blacklist.runtime_prefix_module?(mod),
        uniq: true,
        do: mod
  end
end
