defmodule Crank.PurityTrace.Guardian do
  @moduledoc false

  # Per-invocation owner of paused workers. Unlinked from the API caller;
  # traps exits before spawn_link. Quiescence is local: running(token, pid)
  # becomes retired(token, pid) only after the caller attests worker DOWN
  # plus successful trace.delivered. Only retired may issue one Coordinator
  # replace. Guardian calls Coordinator.close only on caller DOWN.

  use GenServer

  alias Crank.PurityTrace.Coordinator

  @call_timeout :infinity

  @spec start(pid(), pid()) :: {:ok, pid(), reference()} | {:error, term()}
  def start(caller, coordinator) when is_pid(caller) and is_pid(coordinator) do
    case GenServer.start(__MODULE__, {caller, self(), coordinator}) do
      {:ok, pid} ->
        receive do
          {:guardian_ready, ^pid, op_ref} -> {:ok, pid, op_ref}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec setup(pid(), pid(), [term()], (-> term()), pos_integer(), boolean()) ::
          {term(), pid(), pos_integer()}
  def setup(pid, tracer, forbidden, fun, heap_words, check_atom_table)
      when is_pid(pid) and is_pid(tracer) and is_function(fun, 0) do
    unwrap(call(pid, {:setup, tracer, forbidden, fun, heap_words, check_atom_table}))
  end

  @spec retire(pid(), pos_integer(), pid()) :: :ok | {:error, term()}
  def retire(pid, generation, worker)
      when is_pid(pid) and is_integer(generation) and is_pid(worker) do
    call(pid, {:retire, generation, worker})
  end

  @spec replace(pid(), (-> term()), pos_integer(), boolean()) :: {pid(), pos_integer()}
  def replace(pid, fun, heap_words, check_atom_table)
      when is_pid(pid) and is_function(fun, 0) do
    unwrap(call(pid, {:replace, fun, heap_words, check_atom_table}))
  end

  @spec kill_current(pid(), pos_integer(), pid()) :: :ok | {:error, term()}
  def kill_current(pid, generation, worker)
      when is_pid(pid) and is_integer(generation) and is_pid(worker) do
    call(pid, {:kill_current, generation, worker})
  end

  defp call(pid, request), do: GenServer.call(pid, request, @call_timeout)

  defp unwrap({:ok, session, worker, gen}), do: {session, worker, gen}
  defp unwrap({:ok, worker, gen}), do: {worker, gen}
  defp unwrap({:raise, kind, reason, stack}), do: :erlang.raise(kind, reason, stack)
  defp unwrap(other), do: other

  @impl true
  def init({caller, starter, coordinator}) do
    cond do
      not is_pid(coordinator) ->
        {:stop, :coordinator_missing}

      Process.info(coordinator) == nil ->
        {:stop, :coordinator_missing}

      true ->
        Process.flag(:trap_exit, true)
        caller_ref = Process.monitor(caller)
        coordinator_ref = Process.monitor(coordinator)
        op_ref = make_ref()
        send(starter, {:guardian_ready, self(), op_ref})

        {:ok,
         %{
           caller: caller,
           caller_ref: caller_ref,
           coordinator: coordinator,
           coordinator_ref: coordinator_ref,
           op_ref: op_ref,
           generation: nil,
           worker: nil,
           status: :idle,
           heap_words: nil,
           check_atom_table: nil
         }}
    end
  end

  @impl true
  def handle_call({:setup, tracer, forbidden, fun, heap_words, check_atom_table}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      tracer != state.caller ->
        {:reply, {:error, :tracer_mismatch}, state}

      state.status != :idle ->
        {:reply, {:error, :already_started}, state}

      true ->
        worker = spawn_linked_worker(fun, heap_words, check_atom_table)

        case Coordinator.open(state.coordinator, state.op_ref, self(), tracer, forbidden, worker) do
          {:ok, session, 1} ->
            # Ledger owns cleanup; drop the link so the worker result EXIT is not copied here.
            true = Process.unlink(worker)

            {:reply, {:ok, session, worker, 1},
             %{
               state
               | generation: 1,
                 worker: worker,
                 status: :running,
                 heap_words: heap_words,
                 check_atom_table: check_atom_table
             }}

          other ->
            kill_await(worker)
            {:reply, other, state}
        end
    end
  end

  def handle_call({:retire, generation, worker}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.status == :running and state.generation == generation and state.worker == worker and
          worker_dead?(worker) ->
        {:reply, :ok, %{state | status: :retired}}

      true ->
        {:reply, {:error, :not_running}, state}
    end
  end

  def handle_call({:replace, fun, heap_words, check_atom_table}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.status != :retired ->
        {:reply, {:error, :not_retired}, state}

      true ->
        next = spawn_linked_worker(fun, heap_words, check_atom_table)

        case Coordinator.replace(
               state.coordinator,
               state.op_ref,
               self(),
               state.generation,
               state.worker,
               next
             ) do
          {:ok, next_gen} ->
            # Same as setup: Coordinator adopted next; do not copy its EXIT payload.
            true = Process.unlink(next)

            {:reply, {:ok, next, next_gen},
             %{state | generation: next_gen, worker: next, status: :running}}

          other ->
            kill_await(next)
            {:reply, other, state}
        end
    end
  end

  def handle_call({:kill_current, generation, worker}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.status == :running and state.generation == generation and state.worker == worker ->
        Process.exit(worker, :kill)
        {:reply, :ok, state}

      true ->
        {:reply, {:error, :not_running}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{caller_ref: ref} = state) do
    try do
      Coordinator.close(state.coordinator, state.op_ref, self())
    catch
      :exit, _ -> :ok
    end

    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{coordinator_ref: ref} = state) do
    if is_pid(state.worker), do: kill_await(state.worker)
    {:stop, {:shutdown, :coordinator_down}, %{state | worker: nil}}
  end

  def handle_info({:EXIT, pid, _reason}, state) do
    if pid == state.worker do
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{worker: pid}) when is_pid(pid) do
    kill_await(pid)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp caller?({from_pid, _tag}, state), do: from_pid == state.caller

  defp worker_dead?(pid) when is_pid(pid), do: Process.info(pid) == nil

  defp kill_await(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  defp spawn_linked_worker(fun, heap_words, check_atom_table) do
    spawn_link(fn ->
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
end
