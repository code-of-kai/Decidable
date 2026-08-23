defmodule Crank.PurityTrace.Guardian do
  @moduledoc false

  # Per-invocation owner of paused workers. Unlinked from the API caller;
  # traps exits before spawn_link. Coordinator independently observes the
  # exact worker DOWN and sends a handle-free delivery attestation. Guardian
  # only records that attestation and answers the caller's local wait. Only a
  # retired generation may issue one Coordinator replace. Guardian calls
  # Coordinator.close only on caller DOWN.

  use GenServer

  alias Crank.PurityTrace.Coordinator

  @call_timeout :infinity
  @sentinel_control_timeout_ms 5_000
  @sentinel_teardown_timeout_ms 10_000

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
          {pid(), pos_integer(), reference()} | {:error, term()}
  def setup(pid, tracer, forbidden, fun, heap_words, check_atom_table)
      when is_pid(pid) and is_pid(tracer) and is_function(fun, 0) do
    unwrap(call(pid, {:setup, tracer, forbidden, fun, heap_words, check_atom_table}))
  end

  @spec retire(pid(), pos_integer(), pid(), reference(), :no_completion | integer()) ::
          {:ok | :timeout | {:error, term()}, :expired | :within_deadline}
  def retire(pid, generation, worker, result_ref, completion)
      when is_pid(pid) and is_integer(generation) and generation >= 1 and is_pid(worker) and
             is_reference(result_ref) and
             (completion == :no_completion or is_integer(completion)) do
    call(pid, {:retire, generation, worker, result_ref, completion})
  end

  @spec start_current(pid(), pos_integer(), pid(), reference(), timeout()) ::
          :ok | {:error, term()}
  def start_current(pid, generation, worker, result_ref, timeout)
      when is_pid(pid) and is_integer(generation) and generation >= 1 and is_pid(worker) and
             is_reference(result_ref) and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    call(pid, {:start_current, generation, worker, result_ref, timeout})
  end

  @spec replace(pid(), (-> term()), pos_integer(), boolean()) ::
          {pid(), pos_integer(), reference()} | {:error, term()}
  def replace(pid, fun, heap_words, check_atom_table)
      when is_pid(pid) and is_function(fun, 0) do
    unwrap(call(pid, {:replace, fun, heap_words, check_atom_table}))
  end

  defp call(pid, request), do: GenServer.call(pid, request, @call_timeout)

  defp unwrap({:ok, worker, gen, result_ref}), do: {worker, gen, result_ref}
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
           worker_mon: nil,
           worker_down?: false,
           attestation_ref: nil,
           attestation_outcome: nil,
           status: :idle,
           retire_waiter: nil,
           retirement_reply: nil,
           deadline: nil,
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
        {worker, result_ref} =
          spawn_linked_worker(fun, heap_words, check_atom_table, state.caller)

        case start_generation_sentinel(state, 1, worker, result_ref) do
          {:ok, sentinel, sentinel_mon, token} ->
            sentinel = {sentinel, sentinel_mon, token}

            open_generation(
              state,
              worker,
              result_ref,
              sentinel,
              tracer,
              forbidden,
              heap_words,
              check_atom_table
            )

          {:error, reason} ->
            kill_await(worker)

            {:reply, {:error, {:deadline_sentinel_failed, reason}}, state}
            |> revoke_unobserved_result(state)
        end
    end
  end

  def handle_call({:retire, generation, worker, result_ref, completion}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.generation != generation or state.worker != worker or
          state.attestation_ref != result_ref ->
        {:reply, {:error, :not_running}, state}

      state.retirement_reply != nil ->
        {:reply, state.retirement_reply, state}

      state.status in [:paused, :running, :awaiting_retire] and state.retire_waiter == nil ->
        maybe_finish_retirement(%{state | retire_waiter: {from, completion}})

      true ->
        {:reply, {:error, :retire_pending}, state}
    end
  end

  def handle_call(
        {:start_current, generation, worker, result_ref, timeout},
        from,
        state
      ) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.generation != generation or state.worker != worker or
          state.attestation_ref != result_ref ->
        {:reply, {:error, :not_running}, state}

      state.status != :paused ->
        {:reply, {:error, :not_running}, state}

      not startable_deadline?(state.deadline) or state.worker_down? ->
        {:reply, {:error, :not_running}, state}

      true ->
        start_current_worker(state, generation, worker, result_ref, timeout)
        |> revoke_unobserved_result(state)
    end
  end

  def handle_call({:replace, fun, heap_words, check_atom_table}, from, state) do
    cond do
      not caller?(from, state) ->
        {:reply, {:error, :not_caller}, state}

      state.status != :retired ->
        {:reply, {:error, :not_retired}, state}

      true ->
        {next, result_ref} =
          spawn_linked_worker(fun, heap_words, check_atom_table, state.caller)

        next_gen = state.generation + 1

        case start_generation_sentinel(state, next_gen, next, result_ref) do
          {:ok, sentinel, sentinel_mon, token} ->
            replace_generation(
              state,
              next,
              result_ref,
              {sentinel, sentinel_mon, token},
              heap_words,
              check_atom_table
            )

          {:error, reason} ->
            kill_await(next)

            {:reply, {:error, {:deadline_sentinel_failed, reason}}, state}
            |> revoke_unobserved_result(state)
        end
    end
  end

  @impl true
  def handle_info(
        {:deadline_sentinel_outcome, op_ref, generation, worker, result_ref, token, outcome},
        state
      ) do
    case state.deadline do
      %{
        op_ref: ^op_ref,
        generation: ^generation,
        worker: ^worker,
        result_ref: ^result_ref,
        token: ^token,
        outcome: :pending
      }
      when outcome in [:worker_down, :expired] ->
        state
        |> put_in([:deadline, :outcome], outcome)
        |> maybe_finish_retirement()

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:crank_purity_trace_attestation, coordinator, op_ref, generation, worker,
         attestation_ref, outcome},
        state
      ) do
    if coordinator == state.coordinator and op_ref == state.op_ref and
         generation == state.generation and worker == state.worker and
         state.status in [:paused, :running, :awaiting_retire] and
         attestation_ref == state.attestation_ref and worker_dead?(worker) do
      record_attestation(state, outcome)
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{caller_ref: ref} = state) do
    if coordinator_down?(state) do
      if is_pid(state.worker), do: kill_await(state.worker)
      {:stop, {:shutdown, :coordinator_down}, %{state | worker: nil}}
    else
      stop_for_caller_down(state)
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{coordinator_ref: ref} = state) do
    if is_pid(state.worker), do: kill_await(state.worker)
    {:stop, {:shutdown, :coordinator_down}, %{state | worker: nil}}
  end

  def handle_info(
        {:DOWN, ref, :process, worker, _reason},
        %{worker_mon: ref, worker: worker} = state
      ) do
    state = %{state | worker_mon: nil, worker_down?: true}
    maybe_finish_retirement(state)
  end

  def handle_info(
        {:DOWN, ref, :process, sentinel, reason},
        %{deadline: %{sentinel_mon: ref, sentinel: sentinel} = deadline} = state
      ) do
    deadline = %{deadline | sentinel: nil, sentinel_mon: nil, outcome: {:failed, reason}}

    state =
      if state.status == :retired do
        %{state | deadline: deadline, status: {:sentinel_failed, reason}}
      else
        %{state | deadline: deadline}
      end

    if match?({:failed, _}, deadline.outcome) and Process.alive?(state.worker) do
      Process.exit(state.worker, :kill)
    end

    maybe_finish_retirement(state)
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
  def terminate(_reason, state) do
    if is_pid(state.worker), do: kill_await(state.worker)
    _ = stop_generation_sentinel(state.deadline)
    :ok
  end

  defp record_attestation(state, outcome) do
    case outcome do
      :ok ->
        maybe_finish_retirement(%{state | attestation_outcome: :ok})

      :timeout ->
        maybe_finish_retirement(%{state | attestation_outcome: :timeout})

      {:error, reason} ->
        maybe_finish_retirement(%{state | attestation_outcome: {:error, reason}})

      _other ->
        {:noreply, state}
    end
  end

  defp maybe_finish_retirement(state) do
    cond do
      not state.worker_down? ->
        {:noreply, state}

      state.attestation_outcome == nil ->
        {:noreply, state}

      deadline_pending?(state.deadline) ->
        {:noreply, state}

      state.retire_waiter == nil ->
        {:noreply, %{state | status: :awaiting_retire}}

      true ->
        finish_retirement(state)
    end
  end

  defp finish_retirement(%{retire_waiter: {from, completion}} = state) do
    {reply, status} = retirement_outcome(state, completion)
    GenServer.reply(from, reply)

    {:noreply, %{state | status: status, retire_waiter: nil, retirement_reply: reply}}
  end

  defp open_generation(
         state,
         worker,
         result_ref,
         sentinel,
         tracer,
         forbidden,
         heap_words,
         check_atom_table
       ) do
    call_coordinator(state, worker, fn ->
      result =
        Coordinator.open(
          state.coordinator,
          state.op_ref,
          self(),
          tracer,
          forbidden,
          worker,
          result_ref
        )

      adopt_open_result(
        result,
        state,
        worker,
        result_ref,
        sentinel,
        heap_words,
        check_atom_table
      )
    end)
  end

  defp adopt_open_result(
         {:ok, 1},
         state,
         worker,
         result_ref,
         {sentinel, sentinel_mon, token},
         heap_words,
         check_atom_table
       ) do
    worker_mon = Process.monitor(worker)

    {:reply, {:ok, worker, 1, result_ref},
     %{
       state
       | generation: 1,
         worker: worker,
         worker_mon: worker_mon,
         worker_down?: false,
         attestation_ref: result_ref,
         attestation_outcome: nil,
         status: :paused,
         retire_waiter: nil,
         retirement_reply: nil,
         deadline:
           generation_deadline(
             state,
             1,
             worker,
             result_ref,
             token,
             sentinel,
             sentinel_mon
           ),
         heap_words: heap_words,
         check_atom_table: check_atom_table
     }}
  end

  defp adopt_open_result(
         other,
         state,
         worker,
         _result_ref,
         {sentinel, sentinel_mon, token},
         _heap_words,
         _check_atom_table
       ) do
    kill_await(worker)
    stop_generation_sentinel(sentinel, sentinel_mon, token)
    {:reply, other, state}
  end

  defp replace_generation(
         state,
         next,
         result_ref,
         sentinel,
         heap_words,
         check_atom_table
       ) do
    call_coordinator(state, next, fn ->
      result =
        Coordinator.replace(
          state.coordinator,
          state.op_ref,
          self(),
          state.generation,
          state.worker,
          next,
          result_ref
        )

      adopt_replace_result(
        result,
        state,
        next,
        result_ref,
        sentinel,
        heap_words,
        check_atom_table
      )
    end)
  end

  defp adopt_replace_result(
         {:ok, next_gen},
         state,
         next,
         result_ref,
         {sentinel, sentinel_mon, token},
         heap_words,
         check_atom_table
       )
       when next_gen == state.generation + 1 do
    worker_mon = Process.monitor(next)

    next_state =
      %{
        state
        | generation: next_gen,
          worker: next,
          worker_mon: worker_mon,
          worker_down?: false,
          attestation_ref: result_ref,
          attestation_outcome: nil,
          status: :paused,
          retire_waiter: nil,
          retirement_reply: nil,
          deadline:
            generation_deadline(
              state,
              next_gen,
              next,
              result_ref,
              token,
              sentinel,
              sentinel_mon
            ),
          heap_words: heap_words,
          check_atom_table: check_atom_table
      }

    :ok = stop_generation_sentinel(state.deadline)
    {:reply, {:ok, next, next_gen, result_ref}, next_state}
  end

  defp adopt_replace_result(
         other,
         state,
         next,
         _result_ref,
         {sentinel, sentinel_mon, token},
         _heap_words,
         _check_atom_table
       ) do
    kill_await(next)
    stop_generation_sentinel(sentinel, sentinel_mon, token)
    {:reply, other, state}
  end

  defp start_current_worker(state, _generation, worker, _result_ref, 0) do
    expires_at = monotonic_native()
    start_armed_worker(state, worker, nil, expires_at, :expired)
  end

  defp start_current_worker(state, _generation, worker, result_ref, timeout)
       when timeout == :infinity or (is_integer(timeout) and timeout > 0) do
    expires_at = deadline_at(timeout)
    start_armed_worker(state, worker, result_ref, expires_at, :pending)
  end

  defp start_armed_worker(state, worker, result_ref, expires_at, outcome) do
    deadline = %{state.deadline | expires_at: expires_at, outcome: outcome}

    case arm_deadline_sentinel(deadline) do
      :ok ->
        armed_state = %{state | deadline: deadline, status: :running}

        cond do
          coordinator_down?(state) ->
            {:stop, {:shutdown, :coordinator_down}, armed_state}

          caller_down?(state) ->
            stop_for_caller_down(armed_state)

          result_ref == nil ->
            Process.exit(worker, :kill)
            {:reply, :ok, armed_state}

          true ->
            send(worker, {:start, result_ref})
            {:reply, :ok, armed_state}
        end

      {:terminal, terminal_outcome} ->
        terminal_deadline = %{state.deadline | outcome: terminal_outcome}

        {:reply, {:error, :not_running},
         %{state | deadline: terminal_deadline, worker_down?: true}}

      {:error, reason} ->
        kill_await(worker)

        failed_deadline = %{
          deadline
          | sentinel: nil,
            sentinel_mon: nil,
            outcome: {:failed, reason}
        }

        {:reply, {:error, {:deadline_sentinel_failed, reason}},
         %{state | deadline: failed_deadline, status: :running}}
    end
  end

  defp arm_deadline_sentinel(deadline) do
    send(deadline.sentinel, {:arm_deadline_sentinel, deadline.token, deadline.expires_at})

    receive do
      {:deadline_sentinel_armed, token, expires_at, sentinel}
      when token == deadline.token and expires_at == deadline.expires_at and
             sentinel == deadline.sentinel ->
        accept_live_sentinel(deadline.sentinel, deadline.sentinel_mon, :ok, :arm)

      {:deadline_sentinel_outcome, op_ref, generation, worker, result_ref, token, outcome}
      when op_ref == deadline.op_ref and generation == deadline.generation and
             worker == deadline.worker and result_ref == deadline.result_ref and
             token == deadline.token and outcome in [:worker_down, :expired] ->
        {:terminal, outcome}

      {:DOWN, sentinel_mon, :process, sentinel, reason}
      when sentinel_mon == deadline.sentinel_mon and sentinel == deadline.sentinel ->
        {:error, reason}
    after
      @sentinel_control_timeout_ms ->
        hard_kill_join_sentinel(
          deadline.sentinel,
          deadline.sentinel_mon,
          {:control_timeout, :arm}
        )

        {:error, {:control_timeout, :arm}}
    end
  end

  defp start_generation_sentinel(state, generation, worker, result_ref) do
    token = make_ref()
    guardian = self()

    {sentinel, sentinel_mon} =
      :erlang.spawn_opt(
        fn ->
          deadline_sentinel_prepare(
            guardian,
            state.caller,
            state.coordinator,
            state.op_ref,
            generation,
            worker,
            result_ref,
            token
          )
        end,
        [:link, :monitor]
      )

    receive do
      {:deadline_sentinel_ready, op_ref, ^generation, ^worker, ^result_ref, ^token, ^sentinel}
      when op_ref == state.op_ref ->
        accept_live_sentinel(
          sentinel,
          sentinel_mon,
          {:ok, sentinel, sentinel_mon, token},
          :prepare
        )

      {:DOWN, ^sentinel_mon, :process, ^sentinel, reason} ->
        {:error, reason}
    after
      @sentinel_control_timeout_ms ->
        hard_kill_join_sentinel(
          sentinel,
          sentinel_mon,
          {:control_timeout, :prepare}
        )

        {:error, {:control_timeout, :prepare}}
    end
  end

  defp generation_deadline(
         state,
         generation,
         worker,
         result_ref,
         token,
         sentinel,
         sentinel_mon
       ) do
    %{
      op_ref: state.op_ref,
      generation: generation,
      worker: worker,
      result_ref: result_ref,
      token: token,
      sentinel: sentinel,
      sentinel_mon: sentinel_mon,
      expires_at: :not_started,
      outcome: :pending
    }
  end

  defp deadline_sentinel_prepare(
         guardian,
         caller,
         coordinator,
         op_ref,
         generation,
         worker,
         result_ref,
         token
       ) do
    Process.flag(:priority, :max)
    guardian_mon = Process.monitor(guardian)
    caller_mon = Process.monitor(caller)
    coordinator_mon = Process.monitor(coordinator)
    worker_mon = Process.monitor(worker)

    sentinel = %{
      guardian: guardian,
      guardian_mon: guardian_mon,
      caller: caller,
      caller_mon: caller_mon,
      coordinator: coordinator,
      coordinator_mon: coordinator_mon,
      op_ref: op_ref,
      generation: generation,
      worker: worker,
      worker_mon: worker_mon,
      result_ref: result_ref,
      token: token
    }

    send(
      guardian,
      {:deadline_sentinel_ready, op_ref, generation, worker, result_ref, token, self()}
    )

    receive do
      {:arm_deadline_sentinel, ^token, expires_at} ->
        send(guardian, {:deadline_sentinel_armed, token, expires_at, self()})

        deadline_sentinel_wait(sentinel, expires_at)

      {:DOWN, ^guardian_mon, :process, ^guardian, _reason} ->
        kill_monitored(worker, worker_mon)

      {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_caller_loss(sentinel)

      {:DOWN, ^coordinator_mon, :process, ^coordinator, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_coordinator_loss(sentinel)

      {:DOWN, ^worker_mon, :process, ^worker, _reason} ->
        send_sentinel_outcome(sentinel, :worker_down)
        lifecycle_sentinel_wait(sentinel)
    end
  end

  defp deadline_sentinel_wait(sentinel, :infinity) do
    %{
      guardian: guardian,
      guardian_mon: guardian_mon,
      caller: caller,
      caller_mon: caller_mon,
      coordinator: coordinator,
      coordinator_mon: coordinator_mon,
      worker: worker,
      worker_mon: worker_mon
    } = sentinel

    receive do
      {:DOWN, ^worker_mon, :process, ^worker, _reason} ->
        send_sentinel_outcome(sentinel, :worker_down)
        lifecycle_sentinel_wait(sentinel)

      {:DOWN, ^guardian_mon, :process, ^guardian, _reason} ->
        kill_monitored(worker, worker_mon)

      {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_caller_loss(sentinel)

      {:DOWN, ^coordinator_mon, :process, ^coordinator, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_coordinator_loss(sentinel)
    end
  end

  defp deadline_sentinel_wait(sentinel, expires_at) when is_integer(expires_at) do
    %{
      guardian: guardian,
      guardian_mon: guardian_mon,
      caller: caller,
      caller_mon: caller_mon,
      coordinator: coordinator,
      coordinator_mon: coordinator_mon,
      worker: worker,
      worker_mon: worker_mon
    } = sentinel

    receive do
      {:DOWN, ^worker_mon, :process, ^worker, _reason} ->
        outcome =
          if monotonic_native() < expires_at,
            do: :worker_down,
            else: :expired

        send_sentinel_outcome(sentinel, outcome)
        lifecycle_sentinel_wait(sentinel)

      {:DOWN, ^guardian_mon, :process, ^guardian, _reason} ->
        kill_monitored(worker, worker_mon)

      {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_caller_loss(sentinel)

      {:DOWN, ^coordinator_mon, :process, ^coordinator, _reason} ->
        kill_monitored(worker, worker_mon)
        terminate_for_coordinator_loss(sentinel)
    after
      deadline_wait_ms(expires_at) ->
        send_sentinel_outcome(sentinel, :expired)

        kill_monitored(worker, worker_mon)
        lifecycle_sentinel_wait(sentinel)
    end
  end

  defp lifecycle_sentinel_wait(sentinel) do
    %{
      guardian: guardian,
      guardian_mon: guardian_mon,
      caller: caller,
      caller_mon: caller_mon,
      coordinator: coordinator,
      coordinator_mon: coordinator_mon,
      token: token
    } = sentinel

    receive do
      {:retire_deadline_sentinel, ^token} ->
        :ok

      {:DOWN, ^guardian_mon, :process, ^guardian, _reason} ->
        :ok

      {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
        terminate_for_caller_loss(sentinel)

      {:DOWN, ^coordinator_mon, :process, ^coordinator, _reason} ->
        terminate_for_coordinator_loss(sentinel)
    end
  end

  defp terminate_for_coordinator_loss(%{guardian: guardian, token: token} = sentinel) do
    # A sentinel can observe Coordinator loss while Guardian is synchronously
    # waiting for that same sentinel to arm or retire. Calling :sys.terminate/3
    # here would form a cycle. A monitored helper performs the structured
    # shutdown, while the sentinel retains causal ownership until Guardian is
    # known dead. If the helper disappears or stalls, the sentinel hard-kills
    # Guardian instead of returning and orphaning it.
    case spawn_coordinator_loss_terminator(guardian) do
      {:ok, terminator, terminator_mon} ->
        receive do
          {:retire_deadline_sentinel, ^token} ->
            # :sys.terminate reached Guardian. Its exact retirement token is
            # the ownership handoff: Guardian now waits for this sentinel and
            # will complete the structured shutdown after we return.
            :ok

          {:DOWN, ^terminator_mon, :process, ^terminator, _reason} ->
            if Process.alive?(guardian), do: hard_kill_join_guardian(sentinel)
        after
          @sentinel_teardown_timeout_ms ->
            Process.exit(terminator, :kill)
            hard_kill_join_guardian(sentinel)
        end

      :error ->
        hard_kill_join_guardian(sentinel)
    end
  end

  defp spawn_coordinator_loss_terminator(guardian) do
    {terminator, terminator_mon} =
      spawn_monitor(fn ->
        Process.flag(:priority, :max)

        try do
          :sys.terminate(
            guardian,
            {:shutdown, :coordinator_down},
            @sentinel_control_timeout_ms
          )
        catch
          :exit, _reason -> kill_await(guardian)
        end
      end)

    {:ok, terminator, terminator_mon}
  catch
    _kind, _reason -> :error
  end

  defp hard_kill_join_guardian(%{guardian: guardian, guardian_mon: guardian_mon}) do
    # Send the untrappable signal while the link still protects the ownership
    # chain, then unlink so this sentinel can join the existing monitor and
    # prove the Guardian is gone before returning normally.
    Process.exit(guardian, :kill)
    Process.unlink(guardian)

    receive do
      {:DOWN, ^guardian_mon, :process, ^guardian, _reason} -> exit(:killed)
    after
      @sentinel_control_timeout_ms -> exit({:guardian_unjoinable, guardian})
    end
  end

  defp terminate_for_caller_loss(sentinel) do
    if sentinel_coordinator_down?(sentinel) do
      terminate_for_coordinator_loss(sentinel)
    else
      Process.exit(sentinel.guardian, :kill)
    end
  end

  defp sentinel_coordinator_down?(sentinel) do
    receive do
      {:DOWN, coordinator_mon, :process, coordinator, _reason}
      when coordinator_mon == sentinel.coordinator_mon and coordinator == sentinel.coordinator ->
        true
    after
      0 -> not Process.alive?(sentinel.coordinator)
    end
  end

  defp send_sentinel_outcome(sentinel, outcome) do
    send(
      sentinel.guardian,
      {:deadline_sentinel_outcome, sentinel.op_ref, sentinel.generation, sentinel.worker,
       sentinel.result_ref, sentinel.token, outcome}
    )
  end

  defp kill_monitored(worker, worker_mon) do
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^worker_mon, :process, ^worker, _reason} -> :ok
    end
  end

  defp stop_generation_sentinel(%{
         sentinel: sentinel,
         sentinel_mon: sentinel_mon,
         token: token
       })
       when is_pid(sentinel) and is_reference(sentinel_mon) do
    stop_generation_sentinel(sentinel, sentinel_mon, token)
  end

  defp stop_generation_sentinel(_deadline), do: :ok

  defp stop_generation_sentinel(sentinel, sentinel_mon, token) do
    send(sentinel, {:retire_deadline_sentinel, token})

    receive do
      {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason} -> :ok
    after
      @sentinel_control_timeout_ms ->
        hard_kill_join_sentinel(
          sentinel,
          sentinel_mon,
          {:control_timeout, :stop}
        )

        :ok
    end
  end

  defp hard_kill_join_sentinel(sentinel, sentinel_mon, stage) do
    Process.exit(sentinel, :kill)

    receive do
      {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason} -> :ok
    after
      @sentinel_control_timeout_ms ->
        exit({:shutdown, {:deadline_sentinel_unjoinable, stage}})
    end
  end

  defp accept_live_sentinel(sentinel, sentinel_mon, success, stage) do
    receive do
      {:DOWN, ^sentinel_mon, :process, ^sentinel, reason} ->
        {:error, reason}
    after
      0 ->
        if Process.alive?(sentinel) do
          success
        else
          receive do
            {:DOWN, ^sentinel_mon, :process, ^sentinel, reason} ->
              {:error, reason}
          after
            @sentinel_control_timeout_ms ->
              exit({:shutdown, {:deadline_sentinel_unjoinable, {:admission, stage}}})
          end
        end
    end
  end

  defp deadline_pending?(nil), do: false
  defp deadline_pending?(%{outcome: :pending}), do: true
  defp deadline_pending?(_deadline), do: false

  defp startable_deadline?(%{
         expires_at: :not_started,
         outcome: :pending,
         sentinel: sentinel,
         sentinel_mon: sentinel_mon
       })
       when is_pid(sentinel) and is_reference(sentinel_mon),
       do: true

  defp startable_deadline?(_deadline), do: false

  defp retirement_outcome(%{deadline: %{outcome: {:failed, reason}}}, _completion) do
    reply = {{:error, {:deadline_sentinel_failed, reason}}, :within_deadline}
    {reply, {:attestation_failed, {:deadline_sentinel_failed, reason}, :within_deadline}}
  end

  defp retirement_outcome(%{deadline: %{expires_at: :not_started}}, _completion) do
    reply = {{:error, :worker_died_before_start}, :within_deadline}
    {reply, {:attestation_failed, :worker_died_before_start, :within_deadline}}
  end

  defp retirement_outcome(state, completion) do
    deadline_status = deadline_status(state.deadline, completion)

    case state.attestation_outcome do
      :ok ->
        {{:ok, deadline_status}, :retired}

      :timeout ->
        {{:timeout, deadline_status}, {:attestation_timeout, deadline_status}}

      {:error, reason} ->
        {{{:error, reason}, deadline_status}, {:attestation_failed, reason, deadline_status}}
    end
  end

  defp deadline_status(%{expires_at: :infinity}, _completion), do: :within_deadline

  defp deadline_status(%{expires_at: expires_at}, completed_at)
       when is_integer(expires_at) and is_integer(completed_at) do
    if completed_at < expires_at, do: :within_deadline, else: :expired
  end

  defp deadline_status(%{outcome: :expired}, :no_completion), do: :expired
  defp deadline_status(%{outcome: :worker_down}, :no_completion), do: :within_deadline

  defp call_coordinator(state, extra_worker, fun) when is_function(fun, 0) do
    fun.()
    |> revoke_unobserved_result(state)
  catch
    :exit, reason ->
      coordinator_call_exit(state, extra_worker, reason, __STACKTRACE__)
  end

  defp revoke_unobserved_result({:stop, :normal, next_state} = result, state) do
    if coordinator_down?(state) do
      {:stop, {:shutdown, :coordinator_down}, next_state}
    else
      result
    end
  end

  defp revoke_unobserved_result(callback_result, state) do
    cond do
      coordinator_down?(state) ->
        {:stop, {:shutdown, :coordinator_down}, callback_state(callback_result, state)}

      caller_down?(state) ->
        callback_result
        |> callback_state(state)
        |> stop_for_caller_down()

      true ->
        callback_result
    end
  end

  defp callback_state({:reply, _reply, next_state}, _fallback), do: next_state
  defp callback_state({:noreply, next_state}, _fallback), do: next_state
  defp callback_state({:stop, _reason, next_state}, _fallback), do: next_state
  defp callback_state(_callback_result, fallback), do: fallback

  defp coordinator_down?(state) do
    receive do
      {:DOWN, ref, :process, coordinator, _reason}
      when ref == state.coordinator_ref and coordinator == state.coordinator ->
        true
    after
      0 -> not Process.alive?(state.coordinator)
    end
  end

  defp caller_down?(state) do
    receive do
      {:DOWN, ref, :process, caller, _reason}
      when ref == state.caller_ref and caller == state.caller ->
        true
    after
      0 -> not Process.alive?(state.caller)
    end
  end

  defp stop_for_caller_down(state) do
    if is_pid(state.worker), do: kill_await(state.worker)

    try do
      Coordinator.close(state.coordinator, state.op_ref, self())
    catch
      :exit, _reason -> :ok
    end

    {:stop, :normal, %{state | worker: nil}}
  end

  defp coordinator_call_exit(state, extra_worker, reason, stack) do
    if is_pid(extra_worker), do: kill_await(extra_worker)

    if is_pid(state.worker) and state.worker != extra_worker do
      kill_await(state.worker)
    end

    ref = state.coordinator_ref

    receive do
      {:DOWN, ^ref, :process, _pid, _down_reason} ->
        {:stop, {:shutdown, :coordinator_down}, %{state | worker: nil}}
    after
      0 ->
        if Process.info(state.coordinator) == nil do
          receive do
            {:DOWN, ^ref, :process, _pid, _down_reason} ->
              {:stop, {:shutdown, :coordinator_down}, %{state | worker: nil}}
          end
        else
          :erlang.raise(:exit, reason, stack)
        end
    end
  end

  defp caller?({from_pid, _tag}, state), do: from_pid == state.caller

  defp worker_dead?(pid) when is_pid(pid), do: Process.info(pid) == nil

  defp monotonic_native, do: :erlang.monotonic_time()

  defp deadline_at(:infinity), do: :infinity

  defp deadline_at(timeout) when is_integer(timeout) do
    monotonic_native() + System.convert_time_unit(timeout, :millisecond, :native)
  end

  defp deadline_wait_ms(expires_at) do
    remaining = max(expires_at - monotonic_native(), 0)
    native_per_ms = System.convert_time_unit(1, :millisecond, :native)
    div(remaining + native_per_ms - 1, native_per_ms)
  end

  defp kill_await(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  defp spawn_linked_worker(fun, heap_words, check_atom_table, result_to) do
    result_ref = make_ref()

    worker =
      spawn_link(fn ->
        worker = self()
        Process.flag(:max_heap_size, %{size: heap_words, kill: true})

        receive do
          {:start, ^result_ref} -> :ok
        end

        dict_before = Process.get_keys()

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

        sensitive_before_reset = Process.flag(:sensitive, false)

        dict_after = Process.get_keys()

        atom_after =
          if check_atom_table, do: :erlang.system_info(:atom_count), else: 0

        completed_at = :erlang.monotonic_time()

        send(
          result_to,
          {:crank_trace_result, result_ref, worker, captured, dict_before, dict_after,
           atom_before, atom_after, sensitive_before_reset, completed_at}
        )

        :ok
      end)

    {worker, result_ref}
  end
end
