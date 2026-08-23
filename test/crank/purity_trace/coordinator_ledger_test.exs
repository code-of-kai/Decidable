defmodule Crank.PurityTrace.CoordinatorLedgerTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.CoordinatorLedgerTest.MetaOracle
  alias Crank.PurityTrace.Guardian
  alias Crank.PurityTrace.Session
  alias Crank.PurityTrace.Vault
  alias Crank.PurityTraceTest.DestroyObserver

  @public_tail_sha256 "fd91550ca86ae055881fb80289ecad0ff1f5ebb6d666689fa9ddce7e411a9677"
  @arm_failure_forbidden [{DateTime, :utc_now, "0"}]

  setup context do
    if context[:coordinator_kill] do
      :ok = Application.stop(:crank)
      {:ok, _started} = Application.ensure_all_started(:crank)
      supervisor = Process.whereis(Crank.Supervisor)
      assert is_pid(supervisor)

      on_exit(fn ->
        assert Process.whereis(Crank.Supervisor) == supervisor
        assert Process.alive?(supervisor)

        assert Enum.any?(
                 Application.started_applications(),
                 &match?({:crank, _, _}, &1)
               )
      end)
    end

    # The Coordinator is started on first use rather than booted with the
    # application. This file pokes it directly instead of going through
    # `trace_pure/2`, so it has to ask for it.
    {:ok, _pid} = Coordinator.ensure_started()

    :ok
  end

  test "public Crank.PurityTrace module tail is frozen" do
    source = File.read!("lib/crank/purity_trace.ex")
    marker = "defmodule Crank.PurityTrace do\n"

    body =
      case :binary.split(source, marker) do
        [_, rest] -> marker <> rest
      end

    assert sha256(body) == @public_tail_sha256
  end

  test "open is Guardian-only; duplicate guardian is rejected before allocation" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    observer = DestroyObserver.open()

    try do
      tracer = self()

      refute function_exported?(Coordinator, :open, 6)
      refute function_exported?(Coordinator, :replace, 6)

      assert {:error, :not_owner} =
               coordinator_open(coordinator, op, g, tracer, [:rand], worker)

      assert crank_sessions() == baseline

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      assert length(crank_sessions()) == length(baseline) + 1

      op2 = make_ref()
      worker2 = hung_worker(false)

      assert {:error, :guardian_busy} =
               via(g, fn -> coordinator_open(coordinator, op2, g, tracer, [:rand], worker2) end)

      assert length(crank_sessions()) == length(baseline) + 1

      other = guardian_proxy()

      assert {:error, :not_owner} =
               via(other, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      assert {:error, :wrong_ref} =
               via(g, fn -> Coordinator.close(coordinator, make_ref(), g) end)

      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()
      assert crank_sessions() == baseline
      assert Process.alive?(worker) == false
      assert Process.whereis(Coordinator) == coordinator

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0

      Process.exit(worker2, :kill)
      stop_proxy(other)
    after
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "raw lifecycle messages cannot omit or use a non-reference per-generation token" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    guardian = self()
    worker = hung_worker(false)
    op_ref = make_ref()

    try do
      assert {:error, :result_ref_required} =
               GenServer.call(
                 coordinator,
                 {:open, op_ref, guardian, self(), [:rand], worker}
               )

      assert {:error, :invalid_result_ref} =
               GenServer.call(
                 coordinator,
                 {:open, op_ref, guardian, self(), [:rand], worker, nil}
               )

      assert {:error, :result_ref_required} =
               GenServer.call(
                 coordinator,
                 {:replace, op_ref, guardian, 1, worker, worker}
               )

      assert {:error, :invalid_result_ref} =
               GenServer.call(
                 coordinator,
                 {:replace, op_ref, guardian, 1, worker, worker, nil}
               )

      assert {:error, :invalid_request} =
               GenServer.call(
                 coordinator,
                 {:open, :not_a_reference, guardian, self(), [], worker, make_ref()}
               )

      assert Process.whereis(Coordinator) == coordinator
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      if Process.alive?(worker), do: Process.exit(worker, :kill)
    end
  end

  test "open arm failure does not crash Coordinator and leaves no session" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    observer = DestroyObserver.open()

    try do
      tracer = self()

      assert {:raise, :error, reason, stack} =
               via(g, fn ->
                 coordinator_open(coordinator, op, g, tracer, @arm_failure_forbidden, worker)
               end)

      assert match?(%ArgumentError{}, reason) or reason == :badarg
      assert Enum.all?(stack, &sanitized_frame?/1)
      assert contains_crank_session?({make_ref(), {:crank_purity_trace, :sentinel}})
      refute_session_capability({reason, stack})

      assert Process.whereis(Coordinator) == coordinator
      barrier()
      assert crank_sessions() == baseline

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0
    after
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  @tag :coordinator_kill
  test "replacement failure reply cannot retain an owned session across Coordinator death" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()

    try do
      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, self(), [:rand], worker) end)

      assert length(crank_sessions()) == length(baseline) + 1
      Process.exit(worker, :kill)
      await_dead(worker)
      assert %{phase: :retired} = await_phase(op, :retired)

      dead_next = spawn(fn -> :ok end)
      await_dead(dead_next)

      assert {:raise, :error, reason, stack} =
               via(g, fn ->
                 coordinator_replace(coordinator, op, g, 1, worker, dead_next)
               end)

      assert Enum.all?(stack, &sanitized_frame?/1)
      refute_session_capability({reason, stack})
      await_sessions(baseline)

      Process.exit(coordinator, :kill)
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      cleanup(g, worker, baseline)
    end
  end

  test "premature replace is rejected with no session churn" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    observer = DestroyObserver.open()

    try do
      tracer = self()

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      sessions_after_open = crank_sessions()
      next = hung_worker(false)

      assert {:error, :not_retired} =
               via(g, fn -> coordinator_replace(coordinator, op, g, 1, worker, next) end)

      assert crank_sessions() == sessions_after_open
      assert Process.alive?(worker)
      assert Process.alive?(next)

      Process.exit(worker, :kill)
      await_dead(worker)
      assert %{phase: :retired} = await_phase(op, :retired)

      assert {:ok, 2} = via(g, fn -> coordinator_replace(coordinator, op, g, 1, worker, next) end)
      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()
      assert crank_sessions() == baseline
      assert Process.whereis(Coordinator) == coordinator

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0
    after
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "Guardian DOWN kills trap_exit worker and destroys exactly once" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(true)
    op = make_ref()
    observer = DestroyObserver.open()
    worker_ref = Process.monitor(worker)

    try do
      tracer = self()

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      Process.exit(g, :kill)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 1_000
      barrier()

      assert Process.alive?(worker) == false
      assert crank_sessions() == baseline
      assert Process.whereis(Coordinator) == coordinator

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0

      refute_receive {:DOWN, _, :process, ^worker, _}, 100
    after
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "malformed open of B does not disturb active session A" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    ga = guardian_proxy()
    gb = guardian_proxy()
    wa = hung_worker(false)
    wb = hung_worker(false)
    opa = make_ref()
    opb = make_ref()

    try do
      tracer = self()

      assert {:ok, 1} =
               via(ga, fn -> coordinator_open(coordinator, opa, ga, tracer, [:rand], wa) end)

      sessions_with_a = crank_sessions()

      assert {:raise, :error, reason, stack} =
               via(gb, fn ->
                 coordinator_open(coordinator, opb, gb, tracer, @arm_failure_forbidden, wb)
               end)

      assert Enum.all?(stack, &sanitized_frame?/1)
      refute_session_capability({reason, stack})

      assert Process.whereis(Coordinator) == coordinator
      assert crank_sessions() == sessions_with_a

      assert_raise ArgumentError, ~r/ledger entry is owned/, fn ->
        Coordinator.exec(fn -> :ok end)
      end

      assert :ok = Coordinator.close(coordinator, opa, ga)
      barrier()
      assert crank_sessions() == baseline
    after
      cleanup(ga, wa, baseline)
      cleanup(gb, wb, baseline)
    end
  end

  test "Guardian.start refuses a missing or dead Coordinator pid" do
    dead = spawn(fn -> :ok end)
    await_dead(dead)
    assert {:error, :coordinator_missing} = Guardian.start(self(), dead)
  end

  @tag :coordinator_kill
  test "C1-to-C2: in-flight Guardian cannot mutate the successor Coordinator" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {_worker, 1, result_ref} =
        Guardian.setup(
          g,
          self(),
          [:rand],
          fn ->
            receive do
              :never -> :ok
            end
          end,
          heap,
          false
        )

      assert is_reference(result_ref)

      Process.exit(coordinator, :kill)
      new_coord = await_coordinator_restart(coordinator)
      assert new_coord != coordinator
      assert_idle_state(new_coord)

      assert catch_exit(
               coordinator_open(coordinator, make_ref(), g, self(), [:rand], hung_worker(false))
             )

      assert_idle_state(new_coord)
      assert crank_sessions() == baseline
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, forbidden_modules: [:rand])
    after
      cleanup(g, nil, baseline)
    end
  end

  test "Guardian FSM rejects replace before local retired attestation" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    {:ok, g, op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {worker, 1, result_ref} =
        Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

      assert is_reference(result_ref)
      refute_session_capability(:sys.get_state(g))
      refute_session_capability(Process.info(g, :dictionary))

      sessions = crank_sessions()
      assert {:error, :not_retired} = Guardian.replace(g, fn -> :ok end, heap, false)
      assert crank_sessions() == sessions
      assert Process.alive?(worker)
      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()
      assert crank_sessions() == baseline
      assert Process.whereis(Coordinator) == coordinator
    after
      cleanup(g, nil, baseline)
    end
  end

  test "open monitors Guardian before session_create so a death window cannot leak" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(true)
    op = make_ref()
    tracer = self()
    observer = DestroyObserver.open()
    gref = Process.monitor(g)
    wref = Process.monitor(worker)

    try do
      :sys.suspend(coordinator)

      send(
        g,
        {:req, tracer, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end}
      )

      await_mailbox(coordinator, 10_000)
      Process.exit(g, :kill)
      :sys.resume(coordinator)

      assert_receive {:DOWN, ^gref, :process, ^g, _}, 1_000
      assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
      assert Process.alive?(g) == false
      assert Process.alive?(worker) == false
      refute_receive {:DOWN, _, :process, ^g, _}, 100
      refute_receive {:DOWN, _, :process, ^worker, _}, 100

      assert crank_sessions() == baseline
      assert Process.whereis(Coordinator) == coordinator
      assert Process.alive?(coordinator)

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0
    after
      :sys.resume(coordinator)
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "exec/2 default is 30_000 and lifecycle calls use :infinity (meta-trace)" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    oracle = MetaOracle.open([{GenServer, :call, 3}])
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()

    try do
      assert :ok = Coordinator.exec(fn -> :ok end)

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      Process.exit(worker, :kill)
      await_dead(worker)
      assert %{phase: :retired} = await_phase(op, :retired)
      next = hung_worker(false)

      assert {:ok, 2} =
               via(g, fn -> coordinator_replace(coordinator, op, g, 1, worker, next) end)

      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()

      messages = MetaOracle.flush(oracle, coordinator)

      timeouts =
        for {:trace, pid, :call, {GenServer, :call, [dest, request, timeout]}} <- messages,
            pid == tracer or pid == g,
            dest == Coordinator or dest == coordinator,
            tag = request_tag(request),
            tag != :other,
            do: {tag, timeout}

      assert {:exec, 30_000} in timeouts
      assert {:open, :infinity} in timeouts
      assert {:replace, :infinity} in timeouts
      assert {:close, :infinity} in timeouts

      refute Enum.any?(timeouts, fn {tag, timeout} ->
               tag in [:open, :replace, :close] and timeout != :infinity
             end)
    after
      MetaOracle.close(oracle)
      cleanup(g, worker, baseline)
    end
  end

  test "open monitors Guardian before raw Vault session_create (meta-trace order)" do
    coordinator = Process.whereis(Coordinator)
    %{vault: %{pid: vault}} = :sys.get_state(coordinator)
    baseline = crank_sessions()
    oracle = MetaOracle.open([{:erlang, :monitor, 2}, {:trace, :session_create, 3}])
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()

    try do
      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()

      messages = MetaOracle.flush(oracle, coordinator)

      relevant =
        Enum.filter(messages, fn
          {:trace, ^coordinator, :call, {:erlang, :monitor, [:process, ^g]}} ->
            true

          {:trace, ^vault, :call, {:trace, :session_create, [:crank_purity_trace, ^tracer, []]}} ->
            true

          _ ->
            false
        end)

      assert [
               {:trace, ^coordinator, :call, {:erlang, :monitor, [:process, ^g]}},
               {:trace, ^vault, :call,
                {:trace, :session_create, [:crank_purity_trace, ^tracer, []]}}
             ] = relevant
    after
      MetaOracle.close(oracle)
      cleanup(g, worker, baseline)
    end
  end

  test "Guardian stop kill-awaits the unlinked current worker" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    observer = DestroyObserver.open()
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {worker, 1, result_ref} =
        Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

      assert is_reference(result_ref)

      wref = Process.monitor(worker)
      gref = Process.monitor(g)
      assert Process.alive?(worker)
      :sys.suspend(coordinator)

      try do
        GenServer.stop(g, :normal, :infinity)
        assert_receive {:DOWN, ^gref, :process, ^g, _}, 1_000
        assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
        assert Process.alive?(worker) == false
      after
        :sys.resume(coordinator)
      end

      barrier()
      assert crank_sessions() == baseline
      assert Process.whereis(Coordinator) == coordinator

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts == 1
      assert counts.trues == 1
      assert counts.falses == 0
    after
      :sys.resume(coordinator)
      DestroyObserver.close(observer)
      cleanup(g, nil, baseline)
    end
  end

  test "destroy failures retain the private vault with one retry timer until close succeeds" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()
    observer = DestroyObserver.open()

    try do
      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      :sys.replace_state(coordinator, fn state ->
        %{state | destroy_failures_remaining: 20}
      end)

      close_ref = async_call(coordinator, {:close, op, g})
      entry = await_retry_wait(op)

      assert length(entry.waiters) == 1
      assert is_reference(entry.retry.ref)

      assert is_integer(Process.read_timer(entry.retry.ref)) or
               Process.read_timer(entry.retry.ref) == false

      {:messages, msgs} = Process.info(coordinator, :messages)

      retry_msgs =
        Enum.filter(msgs, fn
          {:retry_release, ^op, _} -> true
          _ -> false
        end)

      assert length(retry_msgs) <= 1
      assert Process.alive?(coordinator)
      assert Process.whereis(Coordinator) == coordinator

      join_ref = async_call(coordinator, {:close, op, g})
      joined = await_retry_wait(op)
      assert length(joined.waiters) == 2

      {seen, delays} = observe_retry_schedule(op, 3)
      assert Enum.uniq(seen) == seen
      assert length(seen) == 3
      assert seen == Enum.sort(seen)
      assert delays == Enum.sort(delays)

      assert Enum.zip(seen, delays) ==
               Enum.map(seen, fn attempt ->
                 {attempt, min(250, 10 * :erlang.bsl(1, min(attempt - 1, 5)))}
               end)

      :sys.replace_state(coordinator, fn state ->
        %{state | destroy_failures_remaining: 0}
      end)

      assert {^close_ref, :ok} = await_reply(close_ref)
      assert {^join_ref, :ok} = await_reply(join_ref)
      barrier()
      assert crank_sessions() == baseline

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.attempts >= 1
      assert counts.trues == 1
      assert counts.falses == 0
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | destroy_failures_remaining: 0}
        end)
      end

      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "proxy Guardian DOWN during retry_wait preserves two waiters" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()
    observer = DestroyObserver.open()

    try do
      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      :sys.replace_state(coordinator, fn state ->
        %{state | destroy_failures_remaining: 20}
      end)

      close_ref = async_call(coordinator, {:close, op, g})
      _ = await_retry_wait(op)
      join_ref = async_call(coordinator, {:close, op, g})
      joined = await_retry_wait(op)
      assert length(joined.waiters) == 2

      Process.exit(g, :kill)
      still = await_retry_wait(op)
      assert length(still.waiters) == 2
      assert still.phase == :retry_wait
      assert Process.whereis(Coordinator) == coordinator

      :sys.replace_state(coordinator, fn state ->
        %{state | destroy_failures_remaining: 0}
      end)

      assert {^close_ref, :ok} = await_reply(close_ref)
      assert {^join_ref, :ok} = await_reply(join_ref)
      barrier()
      assert crank_sessions() == baseline

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.trues == 1
      assert counts.falses == 0
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | destroy_failures_remaining: 0}
        end)
      end

      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  @tag :coordinator_kill
  test "Coordinator :kill during active worker restarts empty with no orphans" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    observer = DestroyObserver.open()
    assert DestroyObserver.count(observer, coordinator).attempts == 0
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          g,
          self(),
          [:rand],
          fn ->
            receive do
              :never -> :ok
            end
          end,
          heap,
          false
        )

      assert is_reference(result_ref)

      gref = Process.monitor(g)
      wref = Process.monitor(worker)
      Process.exit(coordinator, :kill)

      assert_receive {:DOWN, ^gref, :process, ^g, _}, 1_000
      assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
      assert Process.alive?(g) == false
      assert Process.alive?(worker) == false

      new_coord = await_coordinator_restart(coordinator)
      assert new_coord != coordinator
      assert Process.alive?(new_coord)
      await_sessions(baseline)

      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, forbidden_modules: [:rand])
      assert Process.whereis(Coordinator) == new_coord
    after
      DestroyObserver.close(observer)
      cleanup(g, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "normal raw Vault loss stops the whole ownership epoch" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, _op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:vault_loss_worker_entered, self()})

            receive do
              :never -> :unexpected
            end
          end,
          heap,
          false
        )

      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
      assert_receive {:vault_loss_worker_entered, ^worker}, 1_000
      %{vault: vault} = :sys.get_state(coordinator)
      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)

      vault_mon = Process.monitor(vault.pid)
      coordinator_mon = Process.monitor(coordinator)
      guardian_mon = Process.monitor(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)

      :sys.replace_state(coordinator, fn state ->
        :ok = Vault.shutdown(state.vault)
        state
      end)

      assert_receive {:DOWN, ^vault_mon, :process, _, :normal}, 1_000

      assert_receive {:DOWN, ^coordinator_mon, :process, _,
                      {:shutdown, :purity_trace_vault_down}},
                     1_000

      assert_receive {:DOWN, ^guardian_mon, :process, _, {:shutdown, :coordinator_down}}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, _, :normal}, 1_000

      successor = await_coordinator_restart(coordinator)
      assert successor != coordinator
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "a Vault DOWN received inside a lifecycle call cannot wedge Coordinator" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    worker = hung_worker(false)
    op_ref = make_ref()
    result_ref = make_ref()
    coordinator_mon = Process.monitor(coordinator)

    guardian =
      spawn(fn ->
        receive do
          {:open, ^coordinator, ^worker, ^op_ref, ^result_ref} ->
            result =
              try do
                Coordinator.open(
                  coordinator,
                  op_ref,
                  self(),
                  parent,
                  [:rand],
                  worker,
                  result_ref
                )
              catch
                :exit, reason -> {:exit, reason}
              end

            send(parent, {:vault_down_open_result, result})
        end
      end)

    gate =
      spawn(fn ->
        result =
          try do
            :sys.replace_state(coordinator, fn state ->
              send(parent, {:vault_shutdown_gate, self()})

              receive do
                :release_vault_shutdown -> :ok
              end

              :ok = Vault.shutdown(state.vault)
              state
            end)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:vault_shutdown_gate_result, result})
      end)

    try do
      assert_receive {:vault_shutdown_gate, ^coordinator}, 1_000
      send(guardian, {:open, coordinator, worker, op_ref, result_ref})
      await_mailbox(coordinator, 10_000)
      send(coordinator, :release_vault_shutdown)

      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator,
                      {:shutdown, :purity_trace_vault_down}},
                     1_000

      assert_receive {:vault_down_open_result, {:exit, reason}}, 1_000
      assert coordinator_open_exit?(reason, coordinator)
      assert_receive {:vault_shutdown_gate_result, _result}, 1_000

      successor = await_coordinator_restart(coordinator)
      assert successor != coordinator
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      if Process.alive?(gate), do: Process.exit(gate, :kill)
      if Process.alive?(guardian), do: Process.exit(guardian, :kill)
      cleanup(nil, worker, baseline)
    end
  end

  @tag :coordinator_kill
  test "Coordinator death during blocked Vault shutdown cannot orphan its ownership epoch" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, _op_ref} = Guardian.start(self(), coordinator)

    {worker, 1, result_ref} =
      Guardian.setup(
        guardian,
        self(),
        [:rand],
        fn ->
          send(parent, {:shutdown_window_worker_entered, self()})

          receive do
            :never -> :unexpected
          end
        end,
        heap,
        false
      )

    assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
    assert_receive {:shutdown_window_worker_entered, ^worker}, 1_000
    %{vault: vault} = :sys.get_state(coordinator)
    %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
    coordinator_mon = Process.monitor(coordinator)
    vault_mon = Process.monitor(vault.pid)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    true = :erlang.suspend_process(vault.pid)

    stopper =
      spawn(fn ->
        result =
          try do
            GenServer.stop(coordinator, :normal, :infinity)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:shutdown_window_stop_result, result})
      end)

    try do
      assert :ok = await_linked_vault_shutdown(coordinator, vault.pid)
      assert Process.alive?(vault.pid)
      assert length(crank_sessions()) == length(baseline) + 1

      Process.exit(coordinator, :kill)

      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:DOWN, ^vault_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, _, {:shutdown, :coordinator_down}}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, _, :normal}, 1_000
      assert_receive {:shutdown_window_stop_result, {:exit, _reason}}, 1_000
      refute Process.alive?(vault.pid)
      refute Process.alive?(guardian)
      refute Process.alive?(worker)
      refute Process.alive?(sentinel)

      await_sessions(baseline)
      successor = await_coordinator_restart(coordinator)
      assert successor != coordinator
      assert_idle_state(successor)
      assert crank_sessions() == baseline
    after
      resume_hard_suspended(vault.pid)
      if Process.alive?(stopper), do: Process.exit(stopper, :kill)
      _ = running_coordinator!()
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  @tag timeout: 60_000
  test "normal Coordinator stop remains graceful with a large owned ledger" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    rows =
      Enum.map(1..250, fn _index ->
        guardian = guardian_proxy()
        worker = hung_worker(false)
        op_ref = make_ref()

        assert {:ok, 1} =
                 via(guardian, fn ->
                   coordinator_open(coordinator, op_ref, guardian, parent, [], worker)
                 end)

        %{guardian: guardian, worker: worker}
      end)

    assert length(crank_sessions()) == length(baseline) + 250
    %{vault: vault} = :sys.get_state(coordinator)
    coordinator_mon = Process.monitor(coordinator)
    vault_mon = Process.monitor(vault.pid)
    worker_monitors = Enum.map(rows, &{&1.worker, Process.monitor(&1.worker)})

    stopper =
      spawn(fn ->
        result =
          try do
            GenServer.stop(coordinator, :normal, :infinity)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:large_ledger_stop_result, result})
      end)

    try do
      result =
        receive do
          {:large_ledger_stop_result, value} -> value
        after
          25_000 -> flunk("normal Coordinator stop did not finish")
        end

      assert result == :ok
      assert_receive {:DOWN, ^vault_mon, :process, _, :normal}, 1_000
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :normal}, 1_000

      Enum.each(worker_monitors, fn {worker, monitor} ->
        assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
      end)

      await_sessions(baseline)
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
    after
      if Process.alive?(stopper), do: Process.exit(stopper, :kill)

      Enum.each(rows, fn row ->
        stop_proxy(row.guardian)
        if Process.alive?(row.worker), do: Process.exit(row.worker, :kill)
      end)

      _ = running_coordinator!()
      await_sessions(baseline)
    end
  end

  @tag :coordinator_kill
  @tag timeout: 30_000
  test "suspended Vault during caller-DOWN close fails the ownership epoch closed" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()

    caller =
      spawn(fn ->
        {:ok, guardian, _op_ref} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(
            guardian,
            self(),
            [:rand],
            fn ->
              send(parent, {:vault_call_timeout_worker_entered, self()})

              receive do
                :never -> :unexpected
              end
            end,
            heap,
            false
          )

        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
        send(parent, {:vault_call_timeout_ready, self(), guardian, worker})

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:vault_call_timeout_ready, ^caller, guardian, worker}, 2_000
    assert_receive {:vault_call_timeout_worker_entered, ^worker}, 1_000
    %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
    %{vault: vault} = :sys.get_state(coordinator)
    caller_mon = Process.monitor(caller)
    coordinator_mon = Process.monitor(coordinator)
    vault_mon = Process.monitor(vault.pid)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    true = :erlang.suspend_process(vault.pid)

    try do
      send(caller, :die)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      assert :ok = await_linked_vault_call(coordinator, vault.pid)
      assert Process.alive?(coordinator)
      assert Process.alive?(vault.pid)
      assert length(crank_sessions()) == length(baseline) + 1

      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator,
                      {:shutdown, :purity_trace_vault_call_timeout}},
                     12_000

      assert_receive {:DOWN, ^vault_mon, :process, _, _reason}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      refute Enum.any?([vault.pid, guardian, worker, sentinel], &Process.alive?/1)

      await_sessions(baseline)
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
    after
      resume_hard_suspended(vault.pid)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "abnormal raw Vault loss kills a suspended Coordinator epoch" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, _op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:suspended_vault_loss_worker_entered, self()})

            receive do
              :never -> :unexpected
            end
          end,
          heap,
          false
        )

      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
      assert_receive {:suspended_vault_loss_worker_entered, ^worker}, 1_000
      %{vault: vault} = :sys.get_state(coordinator)
      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)

      vault_mon = Process.monitor(vault.pid)
      coordinator_mon = Process.monitor(coordinator)
      guardian_mon = Process.monitor(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      :sys.suspend(coordinator)
      Process.exit(vault.pid, :kill)

      assert_receive {:DOWN, ^vault_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^coordinator_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, _, {:shutdown, :coordinator_down}}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, _, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, _, :normal}, 1_000

      successor = await_coordinator_restart(coordinator)
      assert successor != coordinator
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      resume_if_alive(coordinator)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "Coordinator :kill during queued close unblocks waiters and leaves no orphans" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    observer = DestroyObserver.open()
    assert DestroyObserver.count(observer, coordinator).attempts == 0
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()

    try do
      closer =
        spawn(fn ->
          receive do
            :close ->
              try do
                send(tracer, {:c1, Coordinator.close(coordinator, op, g)})
              catch
                :exit, reason -> send(tracer, {:c1, {:exit, reason}})
              end
          end
        end)

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, closer, [:rand], worker) end)

      :sys.replace_state(coordinator, fn state ->
        %{state | destroy_failures_remaining: 10_000}
      end)

      send(closer, :close)
      _ = await_retry_wait(op)

      spawn(fn ->
        send(
          g,
          {:req, self(),
           fn ->
             try do
               Coordinator.close(coordinator, op, g)
             catch
               :exit, reason -> {:exit, reason}
             end
           end}
        )

        receive do
          {:rep, result} -> send(tracer, {:c2, result})
        after
          2_000 -> send(tracer, {:c2, :timeout})
        end
      end)

      await_waiter_count(op, 2)

      cmon = Process.monitor(coordinator)
      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^cmon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:c1, {:exit, _}}, 1_000
      assert_receive {:c2, {:exit, _}}, 1_000

      new_coord = await_coordinator_restart(coordinator)
      assert new_coord != coordinator
      await_sessions(baseline)
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, forbidden_modules: [:rand])
    after
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "worker remains linked to Guardian through adoption and dies with it" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, g, op} = Guardian.start(self(), coordinator)
        send(parent, {:ready, g, op})

        caller_loop(g, op, parent, heap, coordinator)
      end)

    {:ready, g, _op} = receive_ready()
    1 = :erlang.trace(g, true, [:procs])

    try do
      :sys.suspend(coordinator)
      send(caller, :setup)
      assert_receive {:trace, ^g, :spawn, worker, _}, 1_000
      {:links, links} = Process.info(worker, :links)
      assert g in links, "worker must stay linked until Coordinator adopts"

      :sys.resume(coordinator)
      assert_receive {:setup_done, {^worker, 1, result_ref}}, 1_000
      assert is_reference(result_ref)
      {:links, after_links} = Process.info(worker, :links)
      assert g in after_links, "Guardian link must protect the paused ownership window"

      sentinel = :sys.get_state(g).deadline.sentinel
      sentinel_mon = Process.monitor(sentinel)
      {:links, sentinel_links} = Process.info(sentinel, :links)
      assert g in sentinel_links, "Guardian link must protect the sentinel ownership window"

      :sys.suspend(coordinator)
      guardian_mon = Process.monitor(g)
      worker_mon = Process.monitor(worker)

      true = :erlang.suspend_process(sentinel)

      try do
        Process.exit(g, :kill)
        assert_receive {:DOWN, ^guardian_mon, :process, ^g, :killed}, 1_000
        assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
        assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
        refute Process.alive?(worker)
        refute Process.alive?(sentinel)
      after
        resume_hard_suspended(sentinel)
      end

      :sys.resume(coordinator)
      await_sessions(baseline)
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_if_alive(coordinator)

      try do
        :erlang.trace(g, false, [:procs])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: send(caller, :stop)
      cleanup(g, nil, baseline)
    end
  end

  test "lifecycle sentinel kills a paused worker when caller dies before adoption" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, _op} = Guardian.start(self(), coordinator)
        send(parent, {:pre_adoption_ready, guardian})

        receive do
          :setup ->
            Guardian.setup(guardian, self(), [:rand], fn -> :unreachable end, heap, false)
        end
      end)

    assert_receive {:pre_adoption_ready, guardian}, 1_000
    guardian_mon = Process.monitor(guardian)
    1 = :erlang.trace(guardian, true, [:procs])

    try do
      :sys.suspend(coordinator)
      send(caller, :setup)
      assert_receive {:trace, ^guardian, :spawn, worker, _}, 1_000
      worker_mon = Process.monitor(worker)
      caller_mon = Process.monitor(caller)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      refute Process.alive?(worker)

      :sys.resume(coordinator)
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, _reason}, 1_000
      assert await_ledger_idle() == :idle
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_if_alive(coordinator)

      try do
        :erlang.trace(guardian, false, [:procs])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  test "deadline sentinel kills a hung worker while Guardian is suspended" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:deadline_entered, self()})

            receive do
              :never -> :unexpected
            end
          end,
          heap,
          false
        )

      worker_mon = Process.monitor(worker)
      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, 500)
      assert_receive {:deadline_entered, ^worker}, 1_000

      %{deadline: %{sentinel: sentinel, expires_at: expires_at, outcome: :pending}} =
        :sys.get_state(guardian)

      sentinel_mon = Process.monitor(sentinel)
      assert expires_at > :erlang.monotonic_time()
      :sys.suspend(guardian)

      try do
        assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 2_000
        refute_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 100
        assert Process.alive?(sentinel)
        assert :erlang.monotonic_time() >= expires_at
      after
        resume_if_alive(guardian)
      end

      assert {:ok, :expired} =
               Guardian.retire(guardian, 1, worker, result_ref, :no_completion)

      assert :ok = Coordinator.close(coordinator, op, guardian)
      :ok = GenServer.stop(guardian, :normal, :infinity)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_if_alive(guardian)
      cleanup(guardian, nil, baseline)
    end
  end

  test "authenticated completion survives Guardian observation after its deadline" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:completion_entered, self()})

            receive do
              :finish -> :completed_on_time
            end
          end,
          heap,
          false
        )

      worker_mon = Process.monitor(worker)
      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, 1_500)
      assert_receive {:completion_entered, ^worker}, 1_000

      %{deadline: %{sentinel: sentinel, expires_at: expires_at, outcome: :pending}} =
        :sys.get_state(guardian)

      sentinel_mon = Process.monitor(sentinel)
      :sys.suspend(guardian)

      completed_at =
        try do
          send(worker, :finish)

          assert_receive {:crank_trace_result, ^result_ref, ^worker, {:ok, :completed_on_time}, _,
                          _, 0, 0, false, completed_at},
                         1_000

          assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}, 1_000
          refute_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 100
          assert Process.alive?(sentinel)
          assert completed_at < expires_at
          await_native_time(expires_at)
          completed_at
        after
          resume_if_alive(guardian)
        end

      assert {:ok, :within_deadline} =
               Guardian.retire(guardian, 1, worker, result_ref, completed_at)

      assert :ok = Coordinator.close(coordinator, op, guardian)
      :ok = GenServer.stop(guardian, :normal, :infinity)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_if_alive(guardian)
      cleanup(guardian, nil, baseline)
    end
  end

  test "lifecycle sentinel survives worker completion until caller close boundary" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()

    caller =
      spawn(fn ->
        {:ok, guardian, op} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(
            guardian,
            self(),
            [:rand],
            fn ->
              send(parent, {:persistent_entered, self()})

              receive do
                :finish -> :done
              end
            end,
            heap,
            false
          )

        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
        send(parent, {:persistent_ready, guardian, op, worker})

        receive do
          :hold -> :ok
        end
      end)

    assert_receive {:persistent_ready, guardian, _op, worker}, 1_000
    assert_receive {:persistent_entered, ^worker}, 1_000

    try do
      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
      caller_mon = Process.monitor(caller)
      guardian_mon = Process.monitor(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      :sys.suspend(guardian)

      send(worker, :finish)
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}, 1_000
      refute_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 100

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000

      assert await_ledger_idle() == :idle
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_if_alive(guardian)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, worker, baseline)
    end
  end

  @tag :coordinator_kill
  test "lifecycle sentinel kills an infinity worker while Guardian misses Coordinator death" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, _op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:infinity_entered, self()})

            receive do
              :never -> :unexpected
            end
          end,
          heap,
          false
        )

      worker_mon = Process.monitor(worker)
      coordinator_mon = Process.monitor(coordinator)
      guardian_mon = Process.monitor(guardian)
      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
      assert_receive {:infinity_entered, ^worker}, 1_000
      :sys.suspend(guardian)

      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      refute Process.alive?(worker)

      new_coordinator = await_coordinator_restart(coordinator)
      assert_idle_state(new_coordinator)
      resume_if_alive(guardian)

      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, {:shutdown, :coordinator_down}},
                     1_000

      await_sessions(baseline)
    after
      resume_if_alive(guardian)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  @tag timeout: 15_000
  test "Coordinator-loss sentinel retains teardown ownership if its terminator dies" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, _op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, {:bounded_terminator_entered, self()})

            receive do
              :never -> :unexpected
            end
          end,
          heap,
          false
        )

      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      guardian_mon = Process.monitor(guardian)
      coordinator_mon = Process.monitor(coordinator)
      1 = :erlang.trace(sentinel, true, [:procs, {:tracer, self()}])
      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
      assert_receive {:bounded_terminator_entered, ^worker}, 1_000
      true = :erlang.suspend_process(guardian)

      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000

      terminator =
        receive do
          {:trace, ^sentinel, :spawn, pid, _mfa} -> pid
        after
          1_000 -> flunk("sentinel did not spawn the Coordinator-loss terminator")
        end

      terminator_mon = Process.monitor(terminator)
      await_process_function(terminator, {:gen, :do_call, 4})
      assert {:links, []} = Process.info(terminator, :links)
      Process.exit(terminator, :kill)
      assert_receive {:DOWN, ^terminator_mon, :process, ^terminator, :killed}, 1_000

      successor = await_coordinator_restart(coordinator)
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      refute Process.alive?(guardian)
      refute Process.alive?(terminator)
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      resume_hard_suspended(guardian)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  @tag timeout: 15_000
  test "Coordinator DOWN wins caller DOWN in either queued order" do
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    for order <- [[:caller, :coordinator], [:coordinator, :caller]] do
      coordinator = running_coordinator!()

      caller =
        spawn(fn ->
          {:ok, guardian, _op} = Guardian.start(self(), coordinator)

          {worker, 1, _result_ref} =
            Guardian.setup(
              guardian,
              self(),
              [:rand],
              fn -> send(parent, {:dual_down_callback_ran, order}) end,
              heap,
              false
            )

          sentinel = :sys.get_state(guardian).deadline.sentinel
          send(parent, {:dual_down_ready, order, self(), guardian, worker, sentinel})

          receive do
            :hold -> :ok
          end
        end)

      assert_receive {:dual_down_ready, ^order, ^caller, guardian, worker, sentinel}, 2_000

      %{caller_ref: caller_ref, coordinator_ref: coordinator_ref} = :sys.get_state(guardian)
      caller_mon = Process.monitor(caller)
      coordinator_mon = Process.monitor(coordinator)
      guardian_mon = Process.monitor(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      true = :erlang.suspend_process(sentinel)
      true = :erlang.suspend_process(guardian)

      try do
        Enum.each(order, fn
          :caller ->
            Process.exit(caller, :kill)
            assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000

            _messages =
              await_guardian_messages(guardian, fn messages ->
                Enum.any?(
                  messages,
                  &match?({:DOWN, ^caller_ref, :process, ^caller, :killed}, &1)
                )
              end)

          :coordinator ->
            Process.exit(coordinator, :kill)
            assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000

            _messages =
              await_guardian_messages(guardian, fn messages ->
                Enum.any?(
                  messages,
                  &match?({:DOWN, ^coordinator_ref, :process, ^coordinator, :killed}, &1)
                )
              end)
        end)

        messages =
          await_guardian_messages(guardian, fn messages ->
            Enum.any?(
              messages,
              &match?({:DOWN, ^caller_ref, :process, ^caller, :killed}, &1)
            ) and
              Enum.any?(
                messages,
                &match?({:DOWN, ^coordinator_ref, :process, ^coordinator, :killed}, &1)
              )
          end)

        caller_at =
          Enum.find_index(
            messages,
            &match?({:DOWN, ^caller_ref, :process, ^caller, :killed}, &1)
          )

        coordinator_at =
          Enum.find_index(
            messages,
            &match?({:DOWN, ^coordinator_ref, :process, ^coordinator, :killed}, &1)
          )

        assert caller_at < coordinator_at == (order == [:caller, :coordinator])

        Process.exit(sentinel, :kill)
        assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
        true = :erlang.resume_process(guardian)
        assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000

        assert_receive {:DOWN, ^guardian_mon, :process, ^guardian,
                        {:shutdown, :coordinator_down}},
                       1_000

        refute_received {:dual_down_callback_ran, ^order}
        successor = await_coordinator_restart(coordinator)
        assert_idle_state(successor)
        await_sessions(baseline)
      after
        resume_hard_suspended(sentinel)
        resume_hard_suspended(guardian)
        if Process.alive?(caller), do: Process.exit(caller, :kill)
        cleanup(guardian, worker, baseline)
      end
    end
  end

  @tag :coordinator_kill
  @tag timeout: 15_000
  test "armed sentinel gives queued Coordinator loss precedence over earlier caller loss" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, _op} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(
            guardian,
            self(),
            [:rand],
            fn ->
              send(parent, {:sentinel_dual_down_entered, self()})

              receive do
                :never -> :unexpected
              end
            end,
            heap,
            false
          )

        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)
        sentinel = :sys.get_state(guardian).deadline.sentinel
        send(parent, {:sentinel_dual_down_ready, self(), guardian, worker, sentinel})

        receive do
          :hold -> :ok
        end
      end)

    assert_receive {:sentinel_dual_down_ready, ^caller, guardian, worker, sentinel}, 2_000
    assert_receive {:sentinel_dual_down_entered, ^worker}, 1_000
    caller_mon = Process.monitor(caller)
    coordinator_mon = Process.monitor(coordinator)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    1 = :erlang.trace(sentinel, true, [:procs, {:tracer, self()}])
    true = :erlang.suspend_process(guardian)
    true = :erlang.suspend_process(sentinel)

    try do
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000

      _messages =
        await_guardian_messages(sentinel, fn messages ->
          Enum.any?(messages, &match?({:DOWN, _, :process, ^caller, :killed}, &1))
        end)

      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000

      messages =
        await_guardian_messages(sentinel, fn messages ->
          Enum.any?(messages, &match?({:DOWN, _, :process, ^caller, :killed}, &1)) and
            Enum.any?(messages, &match?({:DOWN, _, :process, ^coordinator, :killed}, &1))
        end)

      caller_at =
        Enum.find_index(messages, &match?({:DOWN, _, :process, ^caller, :killed}, &1))

      coordinator_at =
        Enum.find_index(messages, &match?({:DOWN, _, :process, ^coordinator, :killed}, &1))

      assert caller_at < coordinator_at

      true = :erlang.resume_process(sentinel)

      terminator =
        receive do
          {:trace, ^sentinel, :spawn, pid, _mfa} -> pid
        after
          1_000 -> flunk("sentinel masked Coordinator loss instead of spawning terminator")
        end

      terminator_mon = Process.monitor(terminator)
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000

      true = :erlang.resume_process(guardian)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000

      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, {:shutdown, :coordinator_down}},
                     1_000

      assert_receive {:DOWN, ^terminator_mon, :process, ^terminator, :normal}, 1_000
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
      await_sessions(baseline)
    after
      resume_hard_suspended(sentinel)
      resume_hard_suspended(guardian)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, worker, baseline)
    end
  end

  @tag :coordinator_kill
  test "foreign same-name session and worker survive Coordinator kill; owned vanish" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    foreign_tracer = spawn(fn -> foreign_trace_loop(parent) end)
    foreign_worker = foreign_probe_worker(parent)

    foreign_handle = :trace.session_create(:crank_purity_trace, foreign_tracer, [])
    foreign_name = session_name(foreign_handle)

    _ = Code.ensure_loaded(:rand)
    1 = :trace.function(foreign_handle, {:rand, :uniform, 0}, true, [])
    1 = :trace.process(foreign_handle, foreign_worker, true, [:call, :arity])
    foreign_sessions = crank_sessions()
    assert foreign_sessions -- baseline == [foreign_name]
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {worker, 1, result_ref} =
        Guardian.setup(
          g,
          self(),
          [:rand],
          fn ->
            receive do
              :never -> :ok
            end
          end,
          heap,
          false
        )

      assert is_reference(result_ref)

      sessions_with_owned = crank_sessions()
      [owned_name] = sessions_with_owned -- foreign_sessions
      refute owned_name == foreign_name

      refute_session_capability(:sys.get_state(coordinator))
      refute_session_capability(Process.info(coordinator, :dictionary))
      %{vault: vault} = :sys.get_state(coordinator)
      metadata = vault_metadata(coordinator)
      assert metadata.pid == vault.pid
      assert metadata.named_table == false
      assert metadata.protection == :private
      assert metadata.owner == coordinator
      assert metadata.heir == :none
      assert catch_error(:ets.lookup(vault.pid, :any)) == :badarg

      gref = Process.monitor(g)
      wref = Process.monitor(worker)
      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^gref, :process, ^g, _}, 1_000
      assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
      refute Process.alive?(g)
      refute Process.alive?(worker)
      assert Process.alive?(foreign_worker)
      new_coord = await_coordinator_restart(coordinator)
      assert new_coord != coordinator
      assert_idle_state(new_coord)
      await_sessions(foreign_sessions)
      refute owned_name in crank_sessions()

      send(foreign_worker, :probe)

      assert_receive {:foreign_trace, {:trace, ^foreign_worker, :call, {:rand, :uniform, 0}}},
                     1_000

      assert_receive {:foreign_probe_done, ^foreign_worker}, 1_000
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, forbidden_modules: [:rand])

      {:impurity, [_ | _], _trace} =
        Session.trace(fn -> :rand.uniform() end, forbidden_modules: [:rand])
    after
      assert :trace.session_destroy(foreign_handle) == true
      Process.exit(foreign_worker, :kill)
      Process.exit(foreign_tracer, :kill)
      _ = running_coordinator!()
      cleanup(g, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "blocked public trace exits exact coordinator_down; successor is ready" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    caller =
      spawn(fn ->
        result =
          try do
            Session.trace(
              fn ->
                send(parent, {:armed, self()})
                Process.flag(:trap_exit, true)

                receive do
                  :never -> :ok
                end
              end,
              forbidden_modules: [:rand]
            )
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:caller_done, result})
      end)

    caller_mon = Process.monitor(caller)

    try do
      assert_receive {:armed, worker}, 1_000
      wref = Process.monitor(worker)
      Process.exit(coordinator, :kill)

      assert_receive {:caller_done, {:exit, {:guardian_down, {:shutdown, :coordinator_down}}}},
                     2_000

      assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      new_coord = await_coordinator_restart(coordinator)
      assert_idle_state(new_coord)
      await_sessions(baseline)
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, forbidden_modules: [:rand])

      {:impurity, [_ | _], _trace} =
        Session.trace(fn -> :rand.uniform() end, forbidden_modules: [:rand])
    after
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(nil, nil, baseline)
    end
  end

  test "delivery attestation captures the last forbidden call" do
    _ = running_coordinator!()

    assert {:impurity, violations, trace} =
             Session.trace(fn -> :rand.uniform() end, forbidden_modules: [:rand])

    assert {:call, {:rand, :uniform, 0}} in trace
    assert Enum.any?(violations, &(&1.code == "CRANK_PURITY_007"))
  end

  @tag :coordinator_kill
  test "kill during delivery attestation returns exact coordinator_down, not a verdict" do
    coordinator = running_coordinator!()
    parent = self()

    caller =
      spawn(fn ->
        result =
          try do
            Session.trace(
              fn ->
                send(parent, {:pre_exit, self()})

                receive do
                  :go -> :ok
                end
              end,
              forbidden_modules: [:rand]
            )
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:verdict, result})
      end)

    try do
      assert_receive {:pre_exit, worker}, 1_000
      :sys.suspend(coordinator)
      send(worker, :go)
      await_mailbox(coordinator, 10_000)
      Process.exit(coordinator, :kill)

      assert_receive {:verdict, {:exit, {:guardian_down, {:shutdown, :coordinator_down}}}},
                     2_000
    after
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = await_coordinator_restart(coordinator)
    end
  end

  @tag :coordinator_kill
  test "Guardian.setup during Coordinator kill is exact coordinator_down" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, g, _op} = Guardian.start(self(), coordinator)
        send(parent, {:ready, g})

        receive do
          :go -> :ok
        end

        result =
          try do
            Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:setup_result, result})
      end)

    try do
      assert_receive {:ready, g}, 1_000
      gref = Process.monitor(g)
      1 = :erlang.trace(g, true, [:procs])
      :sys.suspend(coordinator)
      send(caller, :go)
      assert_receive {:trace, ^g, :spawn, worker, _}, 1_000
      wref = Process.monitor(worker)
      await_mailbox(coordinator, 10_000)
      Process.exit(coordinator, :kill)

      assert_receive {:DOWN, ^gref, :process, ^g, {:shutdown, :coordinator_down}}, 1_000
      assert_receive {:DOWN, ^wref, :process, ^worker, _}, 1_000
      assert_receive {:setup_result, {:exit, reason}}, 2_000
      assert coordinator_down_exit?(reason)
      refute coordinator_open_exit?(reason, coordinator)
      new_coord = await_coordinator_restart(coordinator)
      assert_idle_state(new_coord)
      await_sessions(baseline)
    after
      resume_if_alive(coordinator)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(nil, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "Guardian.replace during Coordinator kill is exact coordinator_down" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, g, _op} = Guardian.start(self(), coordinator)
        send(parent, {:ready, g})

        {worker, 1, result_ref} =
          Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

        assert is_reference(result_ref)
        wref = Process.monitor(worker)
        :ok = Guardian.start_current(g, 1, worker, result_ref, :infinity)

        completed_at =
          receive do
            {:crank_trace_result, ^result_ref, ^worker, {:ok, :ok}, _, _, 0, 0, false,
             completed_at} ->
              completed_at
          after
            1_000 -> send(parent, {:replace_result, :worker_result_missing})
          end

        receive do
          {:DOWN, ^wref, :process, ^worker, _} -> :ok
        after
          1_000 -> send(parent, {:replace_result, :worker_alive})
        end

        {:ok, :within_deadline} = Guardian.retire(g, 1, worker, result_ref, completed_at)
        send(parent, :retired)

        receive do
          :go -> :ok
        end

        result =
          try do
            Guardian.replace(g, fn -> :ok end, heap, false)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:replace_result, result})
      end)

    try do
      assert_receive {:ready, g}, 1_000
      assert_receive :retired, 2_000
      gref = Process.monitor(g)
      1 = :erlang.trace(g, true, [:procs])
      :sys.suspend(coordinator)
      send(caller, :go)
      assert_receive {:trace, ^g, :spawn, next, _}, 1_000
      nref = Process.monitor(next)
      await_mailbox(coordinator, 10_000)
      Process.exit(coordinator, :kill)

      assert_receive {:DOWN, ^gref, :process, ^g, {:shutdown, :coordinator_down}}, 1_000
      assert_receive {:DOWN, ^nref, :process, ^next, _}, 1_000
      assert_receive {:replace_result, {:exit, reason}}, 2_000
      assert coordinator_down_exit?(reason)
      refute coordinator_open_exit?(reason, coordinator)
      new_coord = await_coordinator_restart(coordinator)
      assert_idle_state(new_coord)
      await_sessions(baseline)
    after
      resume_if_alive(coordinator)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(nil, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "queued open success is revoked when Coordinator dies before Guardian adopts it" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, op} = Guardian.start(self(), coordinator)
        send(parent, {:open_ready, self(), guardian, op})

        receive do
          :open -> :ok
        end

        result =
          try do
            Guardian.setup(guardian, self(), [:rand], fn -> :never_started end, heap, false)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:open_result, result})
      end)

    assert_receive {:open_ready, ^caller, guardian, op}, 1_000
    guardian_mon = Process.monitor(guardian)
    caller_mon = Process.monitor(caller)
    coordinator_mon = Process.monitor(coordinator)
    1 = :erlang.trace(guardian, true, [:procs])

    try do
      :sys.suspend(coordinator)
      send(caller, :open)
      assert_receive {:trace, ^guardian, :spawn, worker, _worker_mfa}, 1_000
      assert_receive {:trace, ^guardian, :spawn, sentinel, _sentinel_mfa}, 1_000
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      await_mailbox(coordinator, 10_000)
      true = :erlang.suspend_process(guardian)
      :sys.resume(coordinator)

      assert %{generation: 1, worker: ^worker, phase: :running} = await_phase(op, :running)
      assert {reply_tag, {:ok, 1}} = await_guardian_success_reply(guardian, 1)
      assert is_reference(reply_tag)
      refute_receive {:open_result, _result}, 100
      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
      assert Process.alive?(guardian)
      refute_receive {:open_result, _result}, 100
      true = :erlang.resume_process(guardian)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      assert_receive {:open_result, {:exit, reason}}, 2_000
      assert coordinator_down_exit?(reason)
      refute coordinator_open_exit?(reason, coordinator)

      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, {:shutdown, :coordinator_down}},
                     2_000

      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      await_sessions(baseline)
      assert_idle_state(successor)
    after
      resume_hard_suspended(guardian)
      resume_if_alive(coordinator)

      try do
        :erlang.trace(guardian, false, [:procs])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  test "queued replace success is revoked when Coordinator dies before Guardian adopts it" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, op} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(guardian, self(), [:rand], fn -> :first end, heap, false)

        worker_mon = Process.monitor(worker)
        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

        completed_at =
          receive do
            {:crank_trace_result, ^result_ref, ^worker, {:ok, :first}, _, _, 0, 0, false, at} ->
              at
          end

        receive do
          {:DOWN, ^worker_mon, :process, ^worker, :normal} -> :ok
        end

        {:ok, :within_deadline} =
          Guardian.retire(guardian, 1, worker, result_ref, completed_at)

        send(parent, {:replace_ready, self(), guardian, op, worker})

        receive do
          :replace -> :ok
        end

        result =
          try do
            Guardian.replace(guardian, fn -> :second end, heap, false)
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:replace_result, result})
      end)

    assert_receive {:replace_ready, ^caller, guardian, op, previous}, 2_000
    refute Process.alive?(previous)
    guardian_mon = Process.monitor(guardian)
    caller_mon = Process.monitor(caller)
    coordinator_mon = Process.monitor(coordinator)
    1 = :erlang.trace(guardian, true, [:procs])

    try do
      :sys.suspend(coordinator)
      send(caller, :replace)
      assert_receive {:trace, ^guardian, :spawn, next, _mfa}, 1_000
      refute next == previous
      next_mon = Process.monitor(next)
      await_mailbox(coordinator, 10_000)
      true = :erlang.suspend_process(guardian)
      :sys.resume(coordinator)

      assert %{
               generation: 2,
               worker: ^next,
               phase: :running,
               attestation_ref: next_result_ref
             } = await_phase(op, :running)

      assert is_reference(next_result_ref)
      assert {reply_tag, {:ok, 2}} = await_guardian_success_reply(guardian, 2)
      assert is_reference(reply_tag)
      assert Process.alive?(next)
      refute_receive {:replace_result, _result}, 100
      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      assert_receive {:DOWN, ^next_mon, :process, ^next, :killed}, 1_000
      successor = await_coordinator_restart(coordinator)
      assert_idle_state(successor)
      assert Process.alive?(guardian)
      true = :erlang.resume_process(guardian)
      assert_receive {:replace_result, {:exit, reason}}, 2_000
      assert coordinator_down_exit?(reason)
      refute coordinator_open_exit?(reason, coordinator)

      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, {:shutdown, :coordinator_down}},
                     2_000

      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      await_sessions(baseline)
      assert_idle_state(successor)
    after
      resume_hard_suspended(guardian)
      resume_if_alive(coordinator)

      try do
        :erlang.trace(guardian, false, [:procs])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(guardian, nil, baseline)
    end
  end

  test "raw Vault keeps session handles outside OTP system state while active" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()

    try do
      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      state = :sys.get_state(coordinator)
      refute_session_capability(state)
      refute Map.has_key?(state.ops[op], :session)
      refute_session_capability(Process.info(coordinator, :dictionary))
      %{vault: vault} = state
      metadata = vault_metadata(coordinator)
      assert metadata.pid == vault.pid
      assert metadata.named_table == false
      assert metadata.protection == :private
      assert metadata.owner == coordinator
      assert metadata.heir == :none
      assert metadata.active_sessions == 1
      assert metadata.pending_deliveries == 0
      assert catch_error(:ets.lookup(vault.pid, op)) == :badarg
      refute_session_capability(Process.info(vault.pid, :dictionary))

      parent = self()
      probe_ref = make_ref()

      :sys.replace_state(coordinator, fn coordinator_state ->
        owned_tables =
          Enum.filter(:ets.all(), fn table -> :ets.info(table, :owner) == vault.pid end)

        reads =
          Enum.map(owned_tables, fn table ->
            try do
              {:readable, :ets.tab2list(table)}
            catch
              :error, :badarg -> :private
            end
          end)

        send(parent, {probe_ref, owned_tables, reads})
        coordinator_state
      end)

      assert_receive {^probe_ref, [_table], [:private]}, 1_000
      assert catch_exit(:sys.get_state(vault.pid, 20))
      assert catch_exit(:sys.replace_state(vault.pid, fn state -> state end, 20))
      assert :ok = Coordinator.close(coordinator, op, g)
    after
      cleanup(g, worker, baseline)
    end
  end

  test "automatic attestation ignores a wrong worker and retires only the exact marker" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()
    flush_ref = make_ref()

    :sys.replace_state(coordinator, fn state ->
      %{state | delivery_mode: {:manual, flush_ref}, flush_timeout_ms: 5_000}
    end)

    try do
      refute function_exported?(Coordinator, :flush, 5)

      assert {:ok, 1} =
               via(g, fn -> coordinator_open(coordinator, op, g, tracer, [:rand], worker) end)

      other = hung_worker(false)
      Process.exit(worker, :kill)
      await_dead(worker)

      assert %{phase: {:attesting, ^flush_ref, timer_ref}} = await_attesting(op, flush_ref)
      assert is_reference(timer_ref)

      send(coordinator, {:trace_delivered, other, flush_ref})

      assert %{phase: {:attesting, ^flush_ref, ^timer_ref}} =
               :sys.get_state(coordinator).ops[op]

      assert :sys.get_state(coordinator).attestations[flush_ref] == {op, 1, worker}

      Process.exit(other, :kill)
      send(coordinator, {:trace_delivered, worker, flush_ref})
      assert %{phase: :retired} = await_phase(op, :retired)
      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      cleanup(g, worker, baseline)
    end
  end

  test "failed manual confirmation cannot leave a stale attestation token" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    guardian = guardian_proxy()
    worker = hung_worker(false)
    op_ref = make_ref()
    flush_ref = make_ref()
    tracer = self()

    :sys.replace_state(coordinator, fn state ->
      %{state | delivery_mode: {:manual, flush_ref}, flush_timeout_ms: 5_000}
    end)

    try do
      assert {:ok, 1} =
               via(guardian, fn ->
                 coordinator_open(coordinator, op_ref, guardian, tracer, [:rand], worker)
               end)

      Process.exit(worker, :kill)
      await_dead(worker)
      assert %{phase: {:attesting, ^flush_ref, _timer_ref}} = await_attesting(op_ref, flush_ref)

      :sys.replace_state(coordinator, fn state ->
        :ok = Vault.cancel_delivery(state.vault, flush_ref)
        state
      end)

      send(coordinator, {:trace_delivered, worker, flush_ref})

      assert %{phase: {:attestation_failed, :stale_delivery}} =
               await_phase(op_ref, {:attestation_failed, :stale_delivery})

      assert :ok = Coordinator.close(coordinator, op_ref, guardian)
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      cleanup(guardian, worker, baseline)
    end
  end

  test "Guardian rejects a wrong per-generation attestation token" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    :sys.replace_state(coordinator, fn state ->
      %{state | delivery_mode: :manual, flush_timeout_ms: 5_000}
    end)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(guardian, self(), [:rand], fn -> :ok end, heap, false)

      monitor_ref = Process.monitor(worker)
      assert :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

      assert_receive {:crank_trace_result, ^result_ref, ^worker, {:ok, :ok}, _, _, 0, 0, false,
                      completed_at},
                     1_000

      assert is_integer(completed_at)

      assert_receive {:DOWN, ^monitor_ref, :process, ^worker, :normal}, 1_000
      assert %{phase: {:attesting, flush_ref, _}} = await_any_attesting(op)

      send(
        guardian,
        {:crank_purity_trace_attestation, coordinator, op, 1, worker, make_ref(), :ok}
      )

      assert :sys.get_state(guardian).status == :running
      send(coordinator, {:trace_delivered, worker, flush_ref})
      assert %{status: :awaiting_retire} = await_guardian_status(guardian, :awaiting_retire)

      assert {:ok, :within_deadline} =
               Guardian.retire(guardian, 1, worker, result_ref, completed_at)

      assert %{status: :retired} = await_guardian_status(guardian, :retired)

      {next_worker, 2, next_result_ref} =
        Guardian.replace(guardian, fn -> :next end, heap, false)

      assert is_reference(next_result_ref)
      refute next_result_ref == result_ref
      next_monitor = Process.monitor(next_worker)

      assert :ok =
               Guardian.start_current(
                 guardian,
                 2,
                 next_worker,
                 next_result_ref,
                 :infinity
               )

      assert_receive {:crank_trace_result, ^next_result_ref, ^next_worker, {:ok, :next}, _, _, 0,
                      0, false, next_completed_at},
                     1_000

      assert is_integer(next_completed_at)

      assert_receive {:DOWN, ^next_monitor, :process, ^next_worker, :normal}, 1_000
      assert %{phase: {:attesting, next_flush_ref, _}} = await_any_attesting(op)
      refute next_flush_ref == flush_ref

      send(
        guardian,
        {:crank_purity_trace_attestation, coordinator, op, 2, next_worker, result_ref, :ok}
      )

      assert :sys.get_state(guardian).status == :running
      send(coordinator, {:trace_delivered, next_worker, next_flush_ref})
      assert %{status: :awaiting_retire} = await_guardian_status(guardian, :awaiting_retire)

      assert {:ok, :within_deadline} =
               Guardian.retire(
                 guardian,
                 2,
                 next_worker,
                 next_result_ref,
                 next_completed_at
               )

      assert %{status: :retired} = await_guardian_status(guardian, :retired)

      assert :ok = Coordinator.close(coordinator, op, guardian)
      assert_idle_state(coordinator)
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      if Process.alive?(guardian), do: GenServer.stop(guardian, :normal, :infinity)
      cleanup(nil, nil, baseline)
    end
  end

  test "a worker that dies while paused retires as an explicit protocol error" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(guardian, self(), [:rand], fn -> :unreachable end, heap, false)

      monitor_ref = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^worker, :killed}, 1_000

      assert {{:error, :worker_died_before_start}, :within_deadline} =
               Guardian.retire(guardian, 1, worker, result_ref, :no_completion)

      assert Process.alive?(guardian)
      assert :ok = Coordinator.close(coordinator, op, guardian)
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      cleanup(guardian, nil, baseline)
    end
  end

  test "worker DOWN before deadline arm cannot strand Guardian" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    parent = self()
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(guardian, self(), [:rand], fn -> :unreachable end, heap, false)

      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
      sentinel_mon = Process.monitor(sentinel)
      :sys.suspend(guardian)

      spawn(fn ->
        await_mailbox(guardian, 10_000)
        worker_mon = Process.monitor(worker)
        Process.exit(worker, :kill)

        receive do
          {:DOWN, ^worker_mon, :process, ^worker, :killed} -> :ok
        end

        await_guardian_outcome(guardian, result_ref, worker, 10_000)
        :sys.resume(guardian)
        send(parent, :down_before_arm_resumed)
      end)

      assert {:error, :not_running} =
               Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

      assert_receive :down_before_arm_resumed, 1_000

      assert %{
               status: :paused,
               worker_down?: true,
               deadline: %{expires_at: :not_started, outcome: :worker_down, sentinel: ^sentinel}
             } = :sys.get_state(guardian)

      assert {{:error, :worker_died_before_start}, :within_deadline} =
               Guardian.retire(guardian, 1, worker, result_ref, :no_completion)

      assert :ok = Coordinator.close(coordinator, op, guardian)
      :ok = GenServer.stop(guardian, :normal, :infinity)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_if_alive(guardian)
      cleanup(guardian, nil, baseline)
    end
  end

  test "start_current rejects a terminal sentinel state without crashing Guardian" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(guardian, self(), [:rand], fn -> :unreachable end, heap, false)

      sentinel = :sys.get_state(guardian).deadline.sentinel

      :sys.replace_state(guardian, fn state ->
        deadline = %{
          state.deadline
          | outcome: :worker_down,
            sentinel: nil,
            sentinel_mon: nil
        }

        %{state | deadline: deadline}
      end)

      sentinel_mon = Process.monitor(sentinel)

      assert {:error, :not_running} =
               Guardian.start_current(guardian, 1, worker, result_ref, 100)

      assert Process.alive?(guardian)
      assert :ok = Coordinator.close(coordinator, op, guardian)
      :ok = GenServer.stop(guardian, :normal, :infinity)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :normal}, 1_000
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      cleanup(guardian, nil, baseline)
    end
  end

  test "paused sentinel failure remains primary over worker death before start" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    heap = div(10_000_000, :erlang.system_info(:wordsize))
    {:ok, guardian, op} = Guardian.start(self(), coordinator)

    try do
      {worker, 1, result_ref} =
        Guardian.setup(guardian, self(), [:rand], fn -> :must_not_run end, heap, false)

      sentinel = :sys.get_state(guardian).deadline.sentinel
      sentinel_mon = Process.monitor(sentinel)
      worker_mon = Process.monitor(worker)
      Process.exit(sentinel, :kill)
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000

      assert %{
               worker_down?: true,
               deadline: %{expires_at: :not_started, outcome: {:failed, :killed}}
             } = :sys.get_state(guardian)

      assert {:error, :not_running} =
               Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

      assert {{:error, {:deadline_sentinel_failed, :killed}}, :within_deadline} =
               Guardian.retire(guardian, 1, worker, result_ref, :no_completion)

      assert :ok = Coordinator.close(coordinator, op, guardian)
      assert :ok = GenServer.stop(guardian, :normal, :infinity)
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      cleanup(guardian, nil, baseline)
    end
  end

  @tag timeout: 15_000
  test "queued sentinel DOWN wins an earlier setup-ready acknowledgement" do
    with_local_spawn_gate(fn ->
      coordinator = running_coordinator!()
      baseline = crank_sessions()
      parent = self()
      heap = div(10_000_000, :erlang.system_info(:wordsize))

      caller =
        spawn(fn ->
          Process.flag(:scheduler, 1)
          {:ok, guardian, _op} = Guardian.start(self(), coordinator)
          send(parent, {:prepare_setup_ready, self(), guardian})

          receive do
            :setup -> :ok
          end

          result =
            Guardian.setup(
              guardian,
              self(),
              [:rand],
              fn -> send(parent, :prepare_setup_ran) end,
              heap,
              false
            )

          send(parent, {:prepare_setup_result, self(), result})

          receive do
            :stop -> :ok = GenServer.stop(guardian, :normal, :infinity)
          end
        end)

      assert_receive {:prepare_setup_ready, ^caller, guardian}, 2_000
      guardian_mon = Process.monitor(guardian)
      caller_mon = Process.monitor(caller)
      1 = :erlang.trace(guardian, true, [:procs, {:tracer, self()}])
      send(caller, :setup)
      {worker, sentinel} = suspend_next_generation_spawns(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)

      try do
        await_sentinel_prepare_wait(guardian)
        true = :erlang.suspend_process(guardian)
        true = :erlang.resume_process(sentinel)

        _messages =
          await_guardian_messages(guardian, fn messages ->
            Enum.any?(
              messages,
              &match?({:deadline_sentinel_ready, _, 1, ^worker, _, _, ^sentinel}, &1)
            )
          end)

        Process.exit(sentinel, :kill)

        messages =
          await_guardian_messages(guardian, fn messages ->
            Enum.any?(
              messages,
              &match?({:deadline_sentinel_ready, _, 1, ^worker, _, _, ^sentinel}, &1)
            ) and
              Enum.any?(messages, &match?({:DOWN, _, :process, ^sentinel, :killed}, &1))
          end)

        assert Enum.any?(messages, &match?({:DOWN, _, :process, ^sentinel, :killed}, &1))
        :erlang.trace(guardian, false, [:all])
        true = :erlang.resume_process(worker)
        true = :erlang.resume_process(guardian)

        assert_receive {:prepare_setup_result, ^caller,
                        {:error, {:deadline_sentinel_failed, :killed}}},
                       2_000

        assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
        assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
        refute_received :prepare_setup_ran

        assert %{status: :idle, generation: nil, worker: nil, deadline: nil} =
                 :sys.get_state(guardian)

        assert Process.info(guardian, :messages) == {:messages, []}
        assert_idle_state(coordinator)
        assert crank_sessions() == baseline
        send(caller, :stop)
        assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 1_000
        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      after
        resume_hard_suspended(worker)
        resume_hard_suspended(sentinel)
        resume_hard_suspended(guardian)

        try do
          :erlang.trace(guardian, false, [:all])
        rescue
          ArgumentError -> :ok
        end

        if Process.alive?(caller), do: Process.exit(caller, :kill)
        cleanup(guardian, worker, baseline)
      end
    end)
  end

  @tag timeout: 15_000
  test "queued sentinel DOWN wins an earlier replace-ready acknowledgement" do
    with_local_spawn_gate(fn ->
      coordinator = running_coordinator!()
      baseline = crank_sessions()
      parent = self()
      heap = div(10_000_000, :erlang.system_info(:wordsize))

      caller =
        spawn(fn ->
          Process.flag(:scheduler, 1)
          {:ok, guardian, op} = Guardian.start(self(), coordinator)

          {worker, 1, result_ref} =
            Guardian.setup(guardian, self(), [:rand], fn -> :first end, heap, false)

          :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

          completed_at =
            receive do
              {:crank_trace_result, ^result_ref, ^worker, {:ok, :first}, _, _, 0, 0, false, at} ->
                at
            end

          {:ok, :within_deadline} =
            Guardian.retire(guardian, 1, worker, result_ref, completed_at)

          send(parent, {:prepare_replace_ready, self(), guardian, op, worker})

          receive do
            :replace -> :ok
          end

          first =
            Guardian.replace(
              guardian,
              fn -> send(parent, :failed_replace_ran) end,
              heap,
              false
            )

          send(parent, {:prepare_replace_result, self(), first})

          receive do
            :retry -> :ok
          end

          retry =
            Guardian.replace(
              guardian,
              fn ->
                send(parent, {:healthy_replace_ran, self()})
                :second
              end,
              heap,
              false
            )

          {next, 2, next_ref} = retry
          start = Guardian.start_current(guardian, 2, next, next_ref, :infinity)

          next_at =
            receive do
              {:crank_trace_result, ^next_ref, ^next, {:ok, :second}, _, _, 0, 0, false, at} ->
                at
            end

          retirement = Guardian.retire(guardian, 2, next, next_ref, next_at)
          send(parent, {:prepare_replace_retry, self(), retry, start, retirement})

          receive do
            :close -> :ok
          end

          :ok = Coordinator.close(coordinator, op, guardian)
          :ok = GenServer.stop(guardian, :normal, :infinity)
        end)

      assert_receive {:prepare_replace_ready, ^caller, guardian, op, previous}, 2_000
      caller_mon = Process.monitor(caller)
      guardian_mon = Process.monitor(guardian)
      1 = :erlang.trace(guardian, true, [:procs, {:tracer, self()}])
      send(caller, :replace)
      {failed_next, failed_sentinel} = suspend_next_generation_spawns(guardian)
      failed_next_mon = Process.monitor(failed_next)
      failed_sentinel_mon = Process.monitor(failed_sentinel)

      try do
        await_sentinel_prepare_wait(guardian)
        true = :erlang.suspend_process(guardian)
        true = :erlang.resume_process(failed_sentinel)

        _messages =
          await_guardian_messages(guardian, fn messages ->
            Enum.any?(
              messages,
              &match?(
                {:deadline_sentinel_ready, _, 2, ^failed_next, _, _, ^failed_sentinel},
                &1
              )
            )
          end)

        Process.exit(failed_sentinel, :kill)

        messages =
          await_guardian_messages(guardian, fn messages ->
            Enum.any?(
              messages,
              &match?(
                {:deadline_sentinel_ready, _, 2, ^failed_next, _, _, ^failed_sentinel},
                &1
              )
            ) and
              Enum.any?(
                messages,
                &match?({:DOWN, _, :process, ^failed_sentinel, :killed}, &1)
              )
          end)

        assert Enum.any?(
                 messages,
                 &match?({:DOWN, _, :process, ^failed_sentinel, :killed}, &1)
               )

        :erlang.trace(guardian, false, [:all])
        true = :erlang.resume_process(failed_next)
        true = :erlang.resume_process(guardian)

        assert_receive {:prepare_replace_result, ^caller,
                        {:error, {:deadline_sentinel_failed, :killed}}},
                       2_000

        assert_receive {:DOWN, ^failed_next_mon, :process, ^failed_next, :killed}, 1_000
        assert_receive {:DOWN, ^failed_sentinel_mon, :process, ^failed_sentinel, :killed}, 1_000
        refute_received :failed_replace_ran
        assert %{generation: 1, worker: ^previous, status: :retired} = :sys.get_state(guardian)
        assert %{generation: 1, worker: ^previous, phase: :retired} = await_phase(op, :retired)
        assert Process.info(guardian, :messages) == {:messages, []}

        send(caller, :retry)
        assert_receive {:healthy_replace_ran, next}, 2_000

        assert_receive {:prepare_replace_retry, ^caller, {^next, 2, next_ref}, :ok,
                        {:ok, :within_deadline}},
                       2_000

        assert is_reference(next_ref)
        assert %{generation: 2, worker: ^next, phase: :retired} = await_phase(op, :retired)
        send(caller, :close)
        assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 1_000
        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
        await_sessions(baseline)
        assert_idle_state(coordinator)
      after
        resume_hard_suspended(failed_next)
        resume_hard_suspended(failed_sentinel)
        resume_hard_suspended(guardian)

        try do
          :erlang.trace(guardian, false, [:all])
        rescue
          ArgumentError -> :ok
        end

        if Process.alive?(caller), do: Process.exit(caller, :kill)
        cleanup(guardian, failed_next, baseline)
      end
    end)
  end

  @tag timeout: 15_000
  test "a suspended pre-arm sentinel cannot retain its generation after caller DOWN" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    caller = arm_wait_caller(self(), coordinator, 20)
    assert_receive {:arm_wait_ready, ^caller, guardian, worker, _result_ref, sentinel}, 2_000
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    true = :erlang.suspend_process(sentinel)

    try do
      send(caller, :start)
      await_sentinel_arm_wait(guardian)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 7_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      refute_received :arm_wait_callback_ran
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_hard_suspended(sentinel)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag :coordinator_kill
  @tag timeout: 15_000
  test "Coordinator loss wins a suspended pre-arm sentinel and leaves no old generation" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    caller = arm_wait_caller(self(), coordinator, :infinity)
    assert_receive {:arm_wait_ready, ^caller, guardian, worker, result_ref, sentinel}, 2_000
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    coordinator_mon = Process.monitor(coordinator)
    true = :erlang.suspend_process(sentinel)

    try do
      send(caller, :start)
      await_sentinel_arm_wait(guardian)
      Process.exit(coordinator, :kill)
      assert_receive {:DOWN, ^coordinator_mon, :process, ^coordinator, :killed}, 1_000
      successor = await_coordinator_restart(coordinator)
      assert_receive {:arm_wait_outcome, ^caller, {:exit, reason}}, 7_000

      assert {{:shutdown, :coordinator_down},
              {GenServer, :call,
               [
                 ^guardian,
                 {:start_current, 1, ^worker, ^result_ref, :infinity},
                 :infinity
               ]}} = reason

      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, {:shutdown, :coordinator_down}},
                     1_000

      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      refute_received :arm_wait_callback_ran
      assert_idle_state(successor)
      assert crank_sessions() == baseline
    after
      resume_hard_suspended(sentinel)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      _ = running_coordinator!()
      cleanup(guardian, nil, baseline)
    end
  end

  @tag timeout: 15_000
  test "queued sentinel DOWN wins an earlier arm acknowledgement" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    caller = arm_wait_caller(self(), coordinator, :infinity)

    assert_receive {:arm_wait_ready, ^caller, guardian, worker, _result_ref, sentinel}, 2_000

    %{deadline: %{sentinel_mon: guardian_sentinel_mon}} = :sys.get_state(guardian)
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)

    try do
      true = :erlang.suspend_process(sentinel)
      send(caller, :start)
      await_sentinel_arm_wait(guardian)
      true = :erlang.suspend_process(guardian)
      true = :erlang.resume_process(sentinel)

      _messages =
        await_guardian_messages(guardian, fn messages ->
          Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1))
        end)

      Process.exit(sentinel, :kill)

      messages =
        await_guardian_messages(guardian, fn messages ->
          Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1)) and
            Enum.any?(messages, fn
              {:DOWN, ^guardian_sentinel_mon, :process, ^sentinel, :killed} -> true
              _other -> false
            end)
        end)

      assert Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1))

      assert Enum.any?(messages, fn
               {:DOWN, ^guardian_sentinel_mon, :process, ^sentinel, :killed} -> true
               _other -> false
             end)

      true = :erlang.resume_process(guardian)

      assert_receive {:arm_wait_outcome, ^caller, {:error, {:deadline_sentinel_failed, :killed}}},
                     2_000

      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 2_000
      refute_received :arm_wait_callback_ran
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_hard_suspended(sentinel)
      resume_hard_suspended(guardian)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag timeout: 15_000
  test "queued caller DOWN after arm acknowledgement prevents worker admission" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    caller = arm_wait_caller(self(), coordinator, :infinity)

    assert_receive {:arm_wait_ready, ^caller, guardian, worker, result_ref, sentinel}, 2_000

    %{caller_ref: guardian_caller_ref, op_ref: op_ref} = :sys.get_state(guardian)
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)
    1 = :erlang.trace(guardian, true, [:send, {:tracer, self()}])

    try do
      true = :erlang.suspend_process(sentinel)
      send(caller, :start)
      await_sentinel_arm_wait(guardian)
      true = :erlang.suspend_process(guardian)
      true = :erlang.resume_process(sentinel)

      _messages =
        await_guardian_messages(guardian, fn messages ->
          Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1))
        end)

      true = :erlang.suspend_process(sentinel)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000

      messages =
        await_guardian_messages(guardian, fn messages ->
          Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1)) and
            Enum.any?(messages, fn
              {:DOWN, ^guardian_caller_ref, :process, ^caller, :killed} -> true
              _other -> false
            end)
        end)

      assert Enum.any?(messages, &match?({:deadline_sentinel_armed, _, :infinity, ^sentinel}, &1))

      assert Enum.any?(messages, fn
               {:DOWN, ^guardian_caller_ref, :process, ^caller, :killed} -> true
               _other -> false
             end)

      true = :erlang.resume_process(guardian)

      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 7_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000

      sends = collect_guardian_sends(guardian)

      refute Enum.any?(sends, fn
               {:trace, ^guardian, :send, {:start, ^result_ref}, ^worker} -> true
               _other -> false
             end)

      assert 1 ==
               Enum.count(sends, fn
                 {:trace, ^guardian, :send,
                  {:"$gen_call", {^guardian, _tag}, {:close, ^op_ref, ^guardian}},
                  ^coordinator} ->
                   true

                 _other ->
                   false
               end)

      refute_received :arm_wait_callback_ran
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_hard_suspended(sentinel)
      resume_hard_suspended(guardian)

      try do
        :erlang.trace(guardian, false, [:all])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag timeout: 15_000
  test "caller DOWN after arm cannot strand a suspended deadline sentinel" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, _op} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(
            guardian,
            self(),
            [:rand],
            fn ->
              send(parent, {:post_arm_entered, self()})

              receive do
                :never -> :unexpected
              end
            end,
            heap,
            false
          )

        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

        %{deadline: %{sentinel: sentinel, expires_at: :infinity, outcome: :pending}} =
          :sys.get_state(guardian)

        send(parent, {:post_arm_ready, self(), guardian, worker, sentinel})

        receive do
          :hold -> :ok
        end
      end)

    assert_receive {:post_arm_ready, ^caller, guardian, worker, sentinel}, 2_000
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)

    try do
      assert_receive {:post_arm_entered, ^worker}, 1_000
      true = :erlang.suspend_process(sentinel)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 7_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, :killed}, 1_000
      refute Process.alive?(worker)
      refute Process.alive?(sentinel)
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_hard_suspended(sentinel)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  @tag timeout: 20_000
  test "forced old-sentinel retirement preserves a committed replace result" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    caller =
      spawn(fn ->
        {:ok, guardian, op} = Guardian.start(self(), coordinator)

        {worker, 1, result_ref} =
          Guardian.setup(guardian, self(), [:rand], fn -> :first end, heap, false)

        worker_mon = Process.monitor(worker)
        :ok = Guardian.start_current(guardian, 1, worker, result_ref, :infinity)

        completed_at =
          receive do
            {:crank_trace_result, ^result_ref, ^worker, {:ok, :first}, _, _, 0, 0, false, at} ->
              at
          end

        receive do
          {:DOWN, ^worker_mon, :process, ^worker, :normal} -> :ok
        end

        {:ok, :within_deadline} =
          Guardian.retire(guardian, 1, worker, result_ref, completed_at)

        old_sentinel = :sys.get_state(guardian).deadline.sentinel
        send(parent, {:replace_stop_ready, self(), guardian, op, worker, old_sentinel})

        receive do
          :replace -> :ok
        end

        result =
          Guardian.replace(
            guardian,
            fn ->
              send(parent, {:replacement_ran, self()})
              :second
            end,
            heap,
            false
          )

        send(parent, {:replace_stop_result, self(), result, :sys.get_state(guardian)})

        case result do
          {next, 2, next_result_ref} ->
            receive do
              :run_replacement -> :ok
            end

            next_mon = Process.monitor(next)
            :ok = Guardian.start_current(guardian, 2, next, next_result_ref, :infinity)

            next_completed_at =
              receive do
                {:crank_trace_result, ^next_result_ref, ^next, {:ok, :second}, _, _, 0, 0, false,
                 at} ->
                  at
              end

            receive do
              {:DOWN, ^next_mon, :process, ^next, :normal} -> :ok
            end

            retirement =
              Guardian.retire(guardian, 2, next, next_result_ref, next_completed_at)

            send(parent, {:replace_stop_completed, self(), retirement})

            receive do
              :close ->
                :ok = Coordinator.close(coordinator, op, guardian)
                :ok = GenServer.stop(guardian, :normal, :infinity)
                send(parent, {:replace_stop_closed, self()})
            end

          _other ->
            :ok
        end
      end)

    assert_receive {:replace_stop_ready, ^caller, guardian, op, previous, old_sentinel}, 2_000
    caller_mon = Process.monitor(caller)
    guardian_mon = Process.monitor(guardian)
    old_sentinel_mon = Process.monitor(old_sentinel)

    try do
      true = :erlang.suspend_process(old_sentinel)
      send(caller, :replace)
      assert_receive {:replace_stop_result, ^caller, result, state}, 7_000
      assert {next, 2, next_result_ref} = result

      assert %{
               generation: 2,
               worker: ^next,
               worker_down?: false,
               attestation_ref: ^next_result_ref,
               status: :paused,
               deadline: %{
                 generation: 2,
                 worker: ^next,
                 result_ref: ^next_result_ref,
                 sentinel: next_sentinel,
                 expires_at: :not_started,
                 outcome: :pending
               }
             } = state

      refute next == previous
      refute next_sentinel == old_sentinel
      assert Process.alive?(next)
      assert Process.alive?(next_sentinel)
      assert_receive {:DOWN, ^old_sentinel_mon, :process, ^old_sentinel, :killed}, 1_000
      refute_received {:replacement_ran, _}

      assert %{
               generation: 2,
               worker: ^next,
               attestation_ref: ^next_result_ref,
               phase: :running
             } = await_phase(op, :running)

      next_sentinel_mon = Process.monitor(next_sentinel)
      send(caller, :run_replacement)
      assert_receive {:replacement_ran, ^next}, 1_000
      assert_receive {:replace_stop_completed, ^caller, {:ok, :within_deadline}}, 2_000
      assert %{generation: 2, worker: ^next, phase: :retired} = await_phase(op, :retired)

      send(caller, :close)
      assert_receive {:replace_stop_closed, ^caller}, 2_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :normal}, 1_000
      assert_receive {:DOWN, ^next_sentinel_mon, :process, ^next_sentinel, :normal}, 1_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      await_sessions(baseline)
      assert_idle_state(coordinator)
    after
      resume_hard_suspended(old_sentinel)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, nil, baseline)
    end
  end

  test "deadline and delivery attestation remain independent verdict axes" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()

    :sys.replace_state(coordinator, fn state ->
      %{state | delivery_mode: :manual, flush_timeout_ms: 30}
    end)

    try do
      assert {:resource_exhausted, :trace_sync_timeout, _trace} =
               Session.trace(fn -> :on_time end,
                 timeout: 500,
                 forbidden_modules: [:rand]
               )

      assert {:resource_exhausted, :timeout, _trace} =
               Session.trace(
                 fn ->
                   receive do
                     :never -> :unexpected
                   end
                 end,
                 timeout: 20,
                 forbidden_modules: [:rand]
               )

      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      cleanup(nil, nil, baseline)
    end
  end

  test "on-time user exceptions survive attestation failure without weakening value verdicts" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()

    try do
      for mode <- [:manual, :fail] do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: mode, flush_timeout_ms: 30}
        end)

        message = "boom-#{mode}"

        assert_raise RuntimeError, message, fn ->
          Session.trace(fn -> raise message end,
            timeout: 500,
            forbidden_modules: [:rand]
          )
        end

        assert catch_throw(
                 Session.trace(fn -> throw({:boom, mode}) end,
                   timeout: 500,
                   forbidden_modules: [:rand]
                 )
               ) == {:boom, mode}

        assert catch_exit(
                 Session.trace(fn -> exit({:boom, mode}) end,
                   timeout: 500,
                   forbidden_modules: [:rand]
                 )
               ) == {:boom, mode}

        case mode do
          :manual ->
            assert {:resource_exhausted, :trace_sync_timeout, _trace} =
                     Session.trace(fn -> :ok end,
                       timeout: 500,
                       forbidden_modules: [:rand]
                     )

          :fail ->
            assert_raise ArgumentError, ~r/trace_delivery_failed/, fn ->
              Session.trace(fn -> :ok end,
                timeout: 500,
                forbidden_modules: [:rand]
              )
            end
        end

        assert_idle_state(coordinator)
        assert crank_sessions() == baseline
      end

      :sys.replace_state(coordinator, fn state ->
        %{state | delivery_mode: :invalid_probe, flush_timeout_ms: 30}
      end)

      assert_raise ArgumentError, ~r/invalid_delivery_mode/, fn ->
        Session.trace(fn -> raise "must not mask invalid delivery mode" end,
          timeout: 500,
          forbidden_modules: [:rand]
        )
      end

      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      cleanup(nil, nil, baseline)
    end
  end

  test "a captured exception completed after the deadline remains a timeout" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    :sys.replace_state(coordinator, fn state ->
      %{state | delivery_mode: :fail, flush_timeout_ms: 30}
    end)

    caller =
      spawn(fn ->
        outcome =
          try do
            {:returned,
             Session.trace(
               fn ->
                 send(parent, {:late_raise_ready, self()})

                 receive do
                   :raise -> raise "late boom"
                 end
               end,
               timeout: 100,
               forbidden_modules: [:rand]
             )}
          rescue
            error -> {:raised, error}
          catch
            kind, reason -> {:caught, kind, reason}
          end

        send(parent, {:late_raise_outcome, self(), outcome})
      end)

    caller_mon = Process.monitor(caller)

    try do
      sentinel =
        receive do
          {:late_raise_ready, worker} ->
            [%{guardian: guardian}] = Map.values(:sys.get_state(coordinator).ops)

            %{deadline: %{sentinel: sentinel, expires_at: expires_at}} =
              :sys.get_state(guardian)

            true = :erlang.suspend_process(sentinel)

            try do
              await_native_time(expires_at)
              send(worker, :raise)
              await_retire_waiter(guardian)
              sentinel
            catch
              kind, reason ->
                resume_hard_suspended(sentinel)
                :erlang.raise(kind, reason, __STACKTRACE__)
            end
        after
          2_000 -> flunk("late exception worker did not start")
        end

      try do
        true = :erlang.resume_process(sentinel)

        assert_receive {:late_raise_outcome, ^caller,
                        {:returned, {:resource_exhausted, :timeout, _trace}}},
                       2_000

        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
        assert_idle_state(coordinator)
        assert crank_sessions() == baseline
      after
        resume_hard_suspended(sentinel)
      end
    after
      if Process.alive?(caller), do: Process.exit(caller, :kill)

      if Process.alive?(coordinator) do
        :sys.replace_state(coordinator, fn state ->
          %{state | delivery_mode: :native, flush_timeout_ms: 5_000}
        end)
      end

      cleanup(nil, nil, baseline)
    end
  end

  test "captured user exception does not mask deadline-sentinel integrity failure" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    caller =
      spawn(fn ->
        outcome =
          try do
            {:returned,
             Session.trace(
               fn ->
                 send(parent, {:sentinel_failure_ready, self()})

                 receive do
                   :raise -> raise "user boom"
                 end
               end,
               timeout: 1_000,
               forbidden_modules: [:rand]
             )}
          rescue
            error -> {:raised, error}
          catch
            kind, reason -> {:caught, kind, reason}
          end

        send(parent, {:sentinel_failure_outcome, self(), outcome})
      end)

    caller_mon = Process.monitor(caller)

    try do
      assert_receive {:sentinel_failure_ready, worker}, 2_000
      [%{guardian: guardian}] = Map.values(:sys.get_state(coordinator).ops)
      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
      true = :erlang.suspend_process(sentinel)

      try do
        send(worker, :raise)
        await_retire_waiter(guardian)
        Process.exit(sentinel, :kill)

        assert_receive {:sentinel_failure_outcome, ^caller, {:raised, %ArgumentError{} = error}},
                       2_000

        assert Exception.message(error) =~ "deadline_sentinel_failed"
        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
        assert_idle_state(coordinator)
        assert crank_sessions() == baseline
      after
        resume_hard_suspended(sentinel)
      end
    after
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(nil, nil, baseline)
    end
  end

  @tag timeout: 15_000
  test "a committed close hard-joins a suspended Guardian and fails closed" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    caller =
      spawn(fn ->
        outcome =
          try do
            {:returned,
             Session.trace(
               fn ->
                 send(parent, {:bounded_join_worker_ready, self()})

                 receive do
                   :finish -> :ok
                 end
               end,
               timeout: :infinity,
               forbidden_modules: [:rand]
             )}
          catch
            kind, reason -> {:caught, kind, reason}
          end

        send(parent, {:bounded_join_outcome, self(), outcome})
      end)

    caller_mon = Process.monitor(caller)

    assert_receive {:bounded_join_worker_ready, worker}, 2_000
    [{op_ref, %{guardian: guardian}}] = Map.to_list(:sys.get_state(coordinator).ops)
    %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)

    try do
      true = :erlang.suspend_process(caller)
      send(worker, :finish)
      assert %{status: :awaiting_retire} = await_guardian_status(guardian, :awaiting_retire)

      true = :erlang.suspend_process(coordinator)
      true = :erlang.resume_process(caller)

      _messages =
        await_guardian_messages(coordinator, fn messages ->
          Enum.any?(messages, fn
            {:"$gen_call", {^caller, _tag}, {:close, ^op_ref, ^guardian}} -> true
            _other -> false
          end)
        end)

      true = :erlang.suspend_process(guardian)
      true = :erlang.resume_process(coordinator)

      assert_receive {:bounded_join_outcome, ^caller, {:caught, :exit, :killed}}, 7_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}, 1_000
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 1_000

      refute Process.alive?(guardian)
      refute Process.alive?(sentinel)
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_hard_suspended(coordinator)
      resume_hard_suspended(guardian)
      resume_hard_suspended(caller)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, worker, baseline)
    end
  end

  @tag timeout: 10_000
  test "an external Guardian kill after close commit is not mistaken for timeout cleanup" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()
    parent = self()

    caller =
      spawn(fn ->
        outcome =
          try do
            {:returned,
             Session.trace(
               fn ->
                 send(parent, {:external_kill_worker_ready, self()})

                 receive do
                   :finish -> :ok
                 end
               end,
               timeout: :infinity,
               forbidden_modules: [:rand]
             )}
          catch
            kind, reason -> {:caught, kind, reason}
          end

        send(parent, {:external_kill_outcome, self(), outcome})
      end)

    caller_mon = Process.monitor(caller)

    assert_receive {:external_kill_worker_ready, worker}, 2_000
    [{op_ref, %{guardian: guardian}}] = Map.to_list(:sys.get_state(coordinator).ops)
    %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
    guardian_mon = Process.monitor(guardian)
    worker_mon = Process.monitor(worker)
    sentinel_mon = Process.monitor(sentinel)

    try do
      true = :erlang.suspend_process(caller)
      send(worker, :finish)
      assert %{status: :awaiting_retire} = await_guardian_status(guardian, :awaiting_retire)

      true = :erlang.suspend_process(coordinator)
      true = :erlang.resume_process(caller)

      _messages =
        await_guardian_messages(coordinator, fn messages ->
          Enum.any?(messages, fn
            {:"$gen_call", {^caller, _tag}, {:close, ^op_ref, ^guardian}} -> true
            _other -> false
          end)
        end)

      true = :erlang.suspend_process(caller)
      true = :erlang.resume_process(coordinator)
      :ok = barrier()

      Process.exit(guardian, :kill)
      assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
      assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 1_000

      true = :erlang.resume_process(caller)

      assert_receive {:external_kill_outcome, ^caller, {:caught, :exit, :killed}}, 2_000
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}, 1_000
      assert_idle_state(coordinator)
      assert crank_sessions() == baseline
    after
      resume_hard_suspended(coordinator)
      resume_hard_suspended(guardian)
      resume_hard_suspended(caller)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
      cleanup(guardian, worker, baseline)
    end
  end

  @tag timeout: 15_000
  test "a killed Guardian inside committed-close force arbitration stays a failure" do
    with_local_spawn_gate(fn ->
      coordinator = running_coordinator!()
      baseline = crank_sessions()
      parent = self()

      caller =
        spawn(fn ->
          Process.flag(:scheduler, 1)
          Process.flag(:priority, :low)

          outcome =
            try do
              {:returned,
               Session.trace(
                 fn ->
                   send(parent, {:force_race_worker_ready, self()})

                   receive do
                     :finish -> :ok
                   end
                 end,
                 timeout: :infinity,
                 forbidden_modules: [:rand]
               )}
            catch
              kind, reason -> {:caught, kind, reason}
            end

          send(parent, {:force_race_outcome, self(), outcome})
        end)

      caller_mon = Process.monitor(caller)
      assert_receive {:force_race_worker_ready, worker}, 2_000
      [{op_ref, %{guardian: guardian}}] = Map.to_list(:sys.get_state(coordinator).ops)
      %{deadline: %{sentinel: sentinel}} = :sys.get_state(guardian)
      guardian_mon = Process.monitor(guardian)
      worker_mon = Process.monitor(worker)
      sentinel_mon = Process.monitor(sentinel)
      trace_session = :trace.session_create(:crank_committed_close_force_race, self(), [])

      try do
        true = :erlang.suspend_process(caller)
        send(worker, :finish)
        assert %{status: :awaiting_retire} = await_guardian_status(guardian, :awaiting_retire)

        true = :erlang.suspend_process(coordinator)
        true = :erlang.resume_process(caller)

        _messages =
          await_guardian_messages(coordinator, fn messages ->
            Enum.any?(messages, fn
              {:"$gen_call", {^caller, _tag}, {:close, ^op_ref, ^guardian}} -> true
              _other -> false
            end)
          end)

        true = :erlang.suspend_process(guardian)
        1 = :trace.process(trace_session, caller, true, [:call, :monotonic_timestamp])

        1 =
          :trace.function(
            trace_session,
            {Session, :force_and_join_guardian, 2},
            true,
            [:local]
          )

        true = :erlang.resume_process(coordinator)

        assert_receive {:trace_ts, ^caller, :call,
                        {Session, :force_and_join_guardian, [^guardian, _gmon]}, _timestamp},
                       7_000

        # Entering the force branch is the semantic boundary: regardless of
        # whether this external kill or Session's own signal wins, a :killed
        # DOWN has no provenance and must never become a clean verdict.
        if Process.alive?(guardian), do: Process.exit(guardian, :kill)

        assert_receive {:DOWN, ^guardian_mon, :process, ^guardian, :killed}, 1_000
        assert_receive {:DOWN, ^sentinel_mon, :process, ^sentinel, _reason}, 1_000
        assert_receive {:force_race_outcome, ^caller, {:caught, :exit, :killed}}, 2_000
        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :normal}, 1_000
        assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}, 1_000
        assert_idle_state(coordinator)
        assert crank_sessions() == baseline
      after
        _ = :trace.session_destroy(trace_session)
        resume_hard_suspended(coordinator)
        resume_hard_suspended(guardian)
        resume_hard_suspended(caller)
        if Process.alive?(caller), do: Process.exit(caller, :kill)
        cleanup(guardian, worker, baseline)
      end
    end)
  end

  test "50 pure and 50 impure traces leave no residue" do
    coordinator = running_coordinator!()
    baseline = crank_sessions()

    results =
      1..100
      |> Task.async_stream(
        fn n ->
          if rem(n, 2) == 0 do
            Session.trace(fn -> n end, forbidden_modules: [:rand])
          else
            Session.trace(fn -> :rand.uniform() end, forbidden_modules: [:rand])
          end
        end,
        max_concurrency: 16,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert length(results) == 100
    assert Enum.count(results, &match?({:ok, _, []}, &1)) == 50
    assert Enum.count(results, &match?({:impurity, [_ | _], _}, &1)) == 50
    assert await_ledger_idle() == :idle
    assert crank_sessions() == baseline
    assert_idle_state(Process.whereis(Coordinator) || coordinator)
  end

  defp running_coordinator! do
    case Coordinator.ensure_started() do
      {:ok, pid} ->
        pid

      other ->
        flunk("Coordinator could not be started: #{inspect(other)}")
    end
  end

  defp await_native_time(target) do
    remaining = target - :erlang.monotonic_time()

    if remaining > 0 do
      native_per_ms = System.convert_time_unit(1, :millisecond, :native)
      wait_ms = div(remaining + native_per_ms - 1, native_per_ms)

      receive do
      after
        wait_ms -> await_native_time(target)
      end
    else
      :ok
    end
  end

  defp assert_idle_state(coordinator) do
    state = :sys.get_state(coordinator)

    assert %{
             ops: %{},
             by_guardian: %{},
             monitors: %{},
             attestations: %{},
             vault: vault
           } = state

    metadata = vault_metadata(coordinator)
    assert metadata.pid == vault.pid
    assert metadata.active_sessions == 0
    assert metadata.pending_deliveries == 0
    assert metadata.owner == coordinator
    assert metadata.heir == :none
    state
  end

  defp vault_metadata(coordinator) do
    parent = self()
    ref = make_ref()

    _state =
      :sys.replace_state(coordinator, fn state ->
        send(parent, {ref, Vault.metadata(state.vault)})
        state
      end)

    receive do
      {^ref, metadata} -> metadata
    after
      1_000 -> flunk("raw Vault did not return handle-free metadata")
    end
  end

  defp session_name({_ref, {:crank_purity_trace, _} = name}), do: name
  defp session_name({:crank_purity_trace, _} = name), do: name

  defp coordinator_down_exit?({:shutdown, :coordinator_down}), do: true
  defp coordinator_down_exit?({:guardian_down, {:shutdown, :coordinator_down}}), do: true
  defp coordinator_down_exit?({{:shutdown, :coordinator_down}, _}), do: true
  defp coordinator_down_exit?(_), do: false

  defp coordinator_open_exit?(reason, coordinator) when is_pid(coordinator) do
    text = inspect(reason)
    text =~ inspect(coordinator) and (text =~ ":open" or text =~ ":replace")
  end

  defp resume_if_alive(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        :sys.resume(pid)
      catch
        :exit, _ -> :ok
      end
    else
      :ok
    end
  end

  defp request_tag({:exec, _}), do: :exec
  defp request_tag({:open, _, _, _, _, _, _}), do: :open
  defp request_tag({:replace, _, _, _, _, _, _}), do: :replace
  defp request_tag({:close, _, _}), do: :close
  defp request_tag(_), do: :other

  defp async_call(coordinator, request) do
    ref = make_ref()
    send(coordinator, {:"$gen_call", {self(), ref}, request})
    ref
  end

  defp await_reply(ref) do
    receive do
      {^ref, reply} -> {ref, reply}
    after
      2_000 -> flunk("Coordinator did not reply to #{inspect(ref)}")
    end
  end

  defp await_retry_wait(op, remaining \\ 10_000)

  defp await_retry_wait(op, remaining) when remaining > 0 do
    case retry_wait_entry(op) do
      %{} = entry ->
        entry

      _ ->
        :erlang.yield()
        await_retry_wait(op, remaining - 1)
    end
  end

  defp await_retry_wait(op, 0) do
    flunk("op #{inspect(op)} never entered :retry_wait")
  end

  defp await_phase(op, phase, remaining \\ 2_000)

  defp await_phase(op, phase, remaining) when remaining > 0 do
    case :sys.get_state(Coordinator).ops[op] do
      %{phase: ^phase} = entry ->
        entry

      _ ->
        receive do
        after
          1 -> await_phase(op, phase, remaining - 1)
        end
    end
  end

  defp await_phase(op, phase, 0),
    do: flunk("op #{inspect(op)} never entered #{inspect(phase)}")

  defp await_attesting(op, flush_ref, remaining \\ 2_000)

  defp await_attesting(op, flush_ref, remaining) when remaining > 0 do
    case :sys.get_state(Coordinator).ops[op] do
      %{phase: {:attesting, ^flush_ref, _}} = entry ->
        entry

      _ ->
        receive do
        after
          1 -> await_attesting(op, flush_ref, remaining - 1)
        end
    end
  end

  defp await_attesting(op, flush_ref, 0),
    do: flunk("op #{inspect(op)} never attested with #{inspect(flush_ref)}")

  defp await_any_attesting(op, remaining \\ 2_000)

  defp await_any_attesting(op, remaining) when remaining > 0 do
    case :sys.get_state(Coordinator).ops[op] do
      %{phase: {:attesting, _flush_ref, _timer_ref}} = entry ->
        entry

      _ ->
        receive do
        after
          1 -> await_any_attesting(op, remaining - 1)
        end
    end
  end

  defp await_any_attesting(op, 0),
    do: flunk("op #{inspect(op)} never entered attestation")

  defp await_guardian_status(guardian, status, remaining \\ 2_000)

  defp await_guardian_status(guardian, status, remaining) when remaining > 0 do
    case :sys.get_state(guardian) do
      %{status: ^status} = state ->
        state

      _ ->
        receive do
        after
          1 -> await_guardian_status(guardian, status, remaining - 1)
        end
    end
  end

  defp await_guardian_status(guardian, status, 0),
    do: flunk("Guardian #{inspect(guardian)} never entered #{inspect(status)}")

  defp retry_wait_entry(op) do
    case :sys.get_state(Coordinator) do
      %{ops: ops} ->
        case Map.get(ops, op) do
          %{phase: :retry_wait} = entry -> entry
          _ -> nil
        end
    end
  end

  defp observe_retry_schedule(op, n) do
    rows =
      Enum.map(1..n, fn _ ->
        entry = await_retry_wait(op)
        attempt = entry.retry.attempt
        remaining = Process.read_timer(entry.retry.ref)
        expected = min(250, 10 * :erlang.bsl(1, min(attempt - 1, 5)))

        assert remaining == false or (is_integer(remaining) and remaining <= expected),
               "retry remaining #{inspect(remaining)} exceeded scheduled #{expected}"

        await_attempt_change(op, attempt)
        {attempt, expected}
      end)

    {Enum.map(rows, &elem(&1, 0)), Enum.map(rows, &elem(&1, 1))}
  end

  defp caller_loop(g, op, parent, heap, coordinator) do
    receive do
      :setup ->
        send(
          parent,
          {:setup_done, Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)}
        )

        caller_loop(g, op, parent, heap, coordinator)

      {:close, from} ->
        send(from, {:closed, Coordinator.close(coordinator, op, g)})
        caller_loop(g, op, parent, heap, coordinator)

      :stop ->
        :ok
    end
  end

  defp arm_wait_caller(parent, coordinator, timeout) do
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    spawn(fn ->
      {:ok, guardian, _op} = Guardian.start(self(), coordinator)

      {worker, 1, result_ref} =
        Guardian.setup(
          guardian,
          self(),
          [:rand],
          fn ->
            send(parent, :arm_wait_callback_ran)
            :unexpected
          end,
          heap,
          false
        )

      sentinel = :sys.get_state(guardian).deadline.sentinel
      send(parent, {:arm_wait_ready, self(), guardian, worker, result_ref, sentinel})

      receive do
        :start ->
          outcome =
            try do
              Guardian.start_current(guardian, 1, worker, result_ref, timeout)
            catch
              :exit, reason -> {:exit, reason}
            end

          send(parent, {:arm_wait_outcome, self(), outcome})
      end
    end)
  end

  defp await_sentinel_arm_wait(guardian, remaining \\ 2_000)

  defp await_sentinel_arm_wait(guardian, remaining) when remaining > 0 do
    case Process.info(guardian, :current_function) do
      {:current_function, {Guardian, :arm_deadline_sentinel, 1}} ->
        :ok

      _other ->
        Process.sleep(1)
        await_sentinel_arm_wait(guardian, remaining - 1)
    end
  end

  defp await_sentinel_arm_wait(guardian, 0),
    do: flunk("Guardian #{inspect(guardian)} never entered sentinel arm wait")

  defp await_guardian_messages(guardian, predicate, remaining \\ 2_000)

  defp await_guardian_messages(guardian, predicate, remaining) when remaining > 0 do
    case Process.info(guardian, :messages) do
      {:messages, messages} ->
        if predicate.(messages) do
          messages
        else
          Process.sleep(1)
          await_guardian_messages(guardian, predicate, remaining - 1)
        end

      nil ->
        flunk("Guardian #{inspect(guardian)} died before the required messages queued")
    end
  end

  defp await_guardian_messages(guardian, _predicate, 0),
    do: flunk("Guardian #{inspect(guardian)} never queued the required messages")

  defp with_local_spawn_gate(fun) do
    old_scheduler = Process.flag(:scheduler, 1)
    old_priority = Process.flag(:priority, :max)

    try do
      fun.()
    after
      Process.flag(:priority, old_priority)
      Process.flag(:scheduler, old_scheduler)
    end
  end

  defp suspend_next_generation_spawns(guardian) do
    worker =
      receive do
        {:trace, ^guardian, :spawn, pid, _mfa} ->
          true = :erlang.suspend_process(pid)
          pid
      after
        2_000 -> flunk("Guardian did not spawn worker")
      end

    sentinel =
      receive do
        {:trace, ^guardian, :spawn, pid, _mfa} ->
          true = :erlang.suspend_process(pid)
          pid
      after
        2_000 -> flunk("Guardian did not spawn sentinel")
      end

    {worker, sentinel}
  end

  defp await_sentinel_prepare_wait(guardian, remaining \\ 2_000)

  defp await_sentinel_prepare_wait(guardian, remaining) when remaining > 0 do
    case Process.info(guardian, :current_function) do
      {:current_function, {Guardian, :start_generation_sentinel, 4}} ->
        :ok

      _other ->
        Process.sleep(1)
        await_sentinel_prepare_wait(guardian, remaining - 1)
    end
  end

  defp await_sentinel_prepare_wait(guardian, 0),
    do: flunk("Guardian #{inspect(guardian)} never entered sentinel prepare wait")

  defp await_process_function(pid, expected, remaining \\ 2_000)

  defp await_process_function(pid, expected, remaining) when remaining > 0 do
    case Process.info(pid, :current_function) do
      {:current_function, ^expected} ->
        :ok

      nil ->
        flunk("process #{inspect(pid)} died before entering #{inspect(expected)}")

      _other ->
        Process.sleep(1)
        await_process_function(pid, expected, remaining - 1)
    end
  end

  defp await_process_function(pid, expected, 0),
    do: flunk("process #{inspect(pid)} never entered #{inspect(expected)}")

  defp collect_guardian_sends(guardian, acc \\ []) do
    receive do
      {:trace, ^guardian, :send, _message, _destination} = trace ->
        collect_guardian_sends(guardian, [trace | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp await_waiter_count(op, n, remaining \\ 10_000)

  defp await_waiter_count(op, n, remaining) when remaining > 0 do
    case retry_wait_entry(op) do
      %{waiters: waiters} when length(waiters) >= n ->
        :ok

      _ ->
        :erlang.yield()
        await_waiter_count(op, n, remaining - 1)
    end
  end

  defp await_waiter_count(op, n, 0) do
    flunk("op #{inspect(op)} never reached #{n} waiters")
  end

  defp receive_ready do
    receive do
      {:ready, g, op} -> {:ready, g, op}
    after
      1_000 -> flunk("Guardian caller did not start")
    end
  end

  defp await_coordinator_restart(old, remaining \\ 2_000)

  defp await_coordinator_restart(old, remaining) when remaining > 0 do
    case Process.whereis(Coordinator) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ ->
        receive do
        after
          1 -> await_coordinator_restart(old, remaining - 1)
        end
    end
  end

  defp await_coordinator_restart(old, 0) do
    case Process.whereis(Coordinator) do
      pid when is_pid(pid) and pid != old ->
        pid

      other ->
        flunk("Coordinator did not restart after kill of #{inspect(old)}, now=#{inspect(other)}")
    end
  end

  defp await_sessions(baseline, remaining \\ 10_000)

  defp await_sessions(baseline, remaining) when remaining > 0 do
    if crank_sessions() == baseline do
      :ok
    else
      :erlang.yield()
      await_sessions(baseline, remaining - 1)
    end
  end

  defp await_sessions(baseline, 0) do
    flunk(
      "sessions did not return to baseline, leftover=#{inspect(crank_sessions() -- baseline)}"
    )
  end

  defp await_attempt_change(op, attempt, remaining \\ 2_000)

  defp await_attempt_change(op, attempt, remaining) when remaining > 0 do
    case retry_wait_entry(op) do
      %{retry: %{attempt: next}} when next != attempt ->
        :ok

      _ ->
        receive do
        after
          1 -> await_attempt_change(op, attempt, remaining - 1)
        end
    end
  end

  defp await_attempt_change(op, attempt, 0) do
    flunk("retry attempt for #{inspect(op)} stayed at #{attempt}")
  end

  defp refute_session_capability(term) do
    refute contains_crank_session?(term),
           "trace-session handle leaked in #{inspect(term, limit: 20)}"
  end

  defp sanitized_frame?({_module, _function, arity, meta})
       when (is_integer(arity) or arity == :unknown) and is_list(meta),
       do: true

  defp sanitized_frame?({_module, _function, arity})
       when is_integer(arity) or arity == :unknown,
       do: true

  defp sanitized_frame?(_frame), do: false

  defp contains_crank_session?(term) do
    case term do
      {:crank_purity_trace, _} -> true
      list when is_list(list) -> Enum.any?(list, &contains_crank_session?/1)
      tuple when is_tuple(tuple) -> contains_crank_session?(Tuple.to_list(tuple))
      map when is_map(map) -> contains_crank_session?(Map.to_list(map))
      _ -> false
    end
  end

  defp await_mailbox(pid, remaining) when remaining > 0 do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n > 0 ->
        :ok

      _ ->
        receive do
        after
          1 -> await_mailbox(pid, remaining - 1)
        end
    end
  end

  defp await_mailbox(pid, 0) do
    flunk("Coordinator #{inspect(pid)} mailbox did not receive the gated call")
  end

  defp await_linked_vault_shutdown(coordinator, vault, remaining \\ 2_000)

  defp await_linked_vault_shutdown(coordinator, vault, remaining) when remaining > 0 do
    case {Process.info(coordinator, :current_function), Process.info(coordinator, :links)} do
      {{:current_function, {Vault, :await_shutdown, 5}}, {:links, links}} ->
        if vault in links do
          :ok
        else
          flunk("Coordinator severed its Vault link before shutdown completed")
        end

      _other ->
        receive do
        after
          1 -> await_linked_vault_shutdown(coordinator, vault, remaining - 1)
        end
    end
  end

  defp await_linked_vault_shutdown(coordinator, vault, 0) do
    flunk(
      "Coordinator never entered linked Vault shutdown: " <>
        inspect(
          {Process.info(coordinator, :current_function), Process.info(coordinator, :links), vault}
        )
    )
  end

  defp await_linked_vault_call(coordinator, vault, remaining \\ 2_000)

  defp await_linked_vault_call(coordinator, vault, remaining) when remaining > 0 do
    case {Process.info(coordinator, :current_function), Process.info(coordinator, :links)} do
      {{:current_function, {Vault, :await_call, 5}}, {:links, links}} ->
        if vault in links do
          :ok
        else
          flunk("Coordinator severed its Vault link during a raw call")
        end

      _other ->
        receive do
        after
          1 -> await_linked_vault_call(coordinator, vault, remaining - 1)
        end
    end
  end

  defp await_linked_vault_call(coordinator, vault, 0) do
    flunk(
      "Coordinator never entered linked Vault call: " <>
        inspect(
          {Process.info(coordinator, :current_function), Process.info(coordinator, :links), vault}
        )
    )
  end

  defp await_guardian_outcome(guardian, result_ref, worker, remaining) when remaining > 0 do
    {:messages, messages} = Process.info(guardian, :messages)

    if Enum.any?(messages, fn
         {:deadline_sentinel_outcome, _op_ref, 1, ^worker, ^result_ref, _token, :worker_down} ->
           true

         _other ->
           false
       end) do
      :ok
    else
      :erlang.yield()
      await_guardian_outcome(guardian, result_ref, worker, remaining - 1)
    end
  end

  defp await_guardian_outcome(guardian, _result_ref, _worker, 0) do
    flunk("Guardian #{inspect(guardian)} did not queue exact worker-DOWN outcome")
  end

  defp await_guardian_success_reply(guardian, generation, remaining \\ 2_000)

  defp await_guardian_success_reply(guardian, generation, remaining) when remaining > 0 do
    case Process.info(guardian, :messages) do
      {:messages, messages} ->
        find_guardian_success_reply(messages, guardian, generation, remaining)

      nil ->
        flunk("Guardian #{inspect(guardian)} died before queued replace reply was observed")
    end
  end

  defp await_guardian_success_reply(guardian, generation, 0) do
    flunk(
      "Guardian #{inspect(guardian)} never queued Coordinator replace reply for generation #{generation}"
    )
  end

  defp await_retire_waiter(guardian, remaining \\ 2_000)

  defp await_retire_waiter(guardian, remaining) when remaining > 0 do
    case :sys.get_state(guardian) do
      %{retire_waiter: waiter, worker_down?: true} when not is_nil(waiter) ->
        :ok

      _other ->
        receive do
        after
          1 -> await_retire_waiter(guardian, remaining - 1)
        end
    end
  end

  defp await_retire_waiter(guardian, 0) do
    flunk("Guardian #{inspect(guardian)} never received completed-result retirement")
  end

  defp find_guardian_success_reply(messages, guardian, generation, remaining) do
    case Enum.find(messages, fn
           {tag, {:ok, ^generation}} when is_reference(tag) -> true
           _other -> false
         end) do
      nil ->
        receive do
        after
          1 -> await_guardian_success_reply(guardian, generation, remaining - 1)
        end

      reply ->
        reply
    end
  end

  defp resume_hard_suspended(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        :erlang.resume_process(pid)
      catch
        :error, :badarg -> :ok
      end
    else
      :ok
    end
  end

  defp hung_worker(trap_exit?) do
    spawn(fn ->
      if trap_exit?, do: Process.flag(:trap_exit, true)

      receive do
        :never -> :ok
      end
    end)
  end

  defp foreign_probe_worker(parent) do
    spawn(fn -> foreign_probe_loop(parent) end)
  end

  defp foreign_probe_loop(parent) do
    receive do
      :probe ->
        _ = :rand.uniform()
        send(parent, {:foreign_probe_done, self()})
        foreign_probe_loop(parent)

      :stop ->
        :ok
    end
  end

  defp foreign_trace_loop(parent) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, {:foreign_trace, message})
        foreign_trace_loop(parent)
    end
  end

  defp guardian_proxy do
    spawn(fn -> proxy_loop() end)
  end

  defp proxy_loop do
    receive do
      {:req, from, fun} ->
        send(from, {:rep, fun.()})
        proxy_loop()

      :stop ->
        :ok
    end
  end

  defp via(guardian, fun) when is_pid(guardian) and is_function(fun, 0) do
    send(guardian, {:req, self(), fun})

    receive do
      {:rep, result} -> result
    after
      5_000 -> flunk("guardian proxy #{inspect(guardian)} did not reply")
    end
  end

  defp stop_proxy(pid) when is_pid(pid), do: send(pid, :stop)

  defp coordinator_open(coordinator, op_ref, guardian, tracer, forbidden, worker) do
    Coordinator.open(coordinator, op_ref, guardian, tracer, forbidden, worker, make_ref())
  end

  defp coordinator_replace(
         coordinator,
         op_ref,
         guardian,
         generation,
         previous_worker,
         next_worker
       ) do
    Coordinator.replace(
      coordinator,
      op_ref,
      guardian,
      generation,
      previous_worker,
      next_worker,
      make_ref()
    )
  end

  defp crank_sessions do
    :trace.session_info(:all)
    |> List.wrap()
    |> Enum.filter(&match?({:crank_purity_trace, _}, &1))
  end

  defp barrier, do: Coordinator.exec(fn -> :ok end)

  defp await_dead(pid) do
    ref = Process.monitor(pid)

    if Process.alive?(pid) do
      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        1_000 -> flunk("pid #{inspect(pid)} did not exit")
      end
    else
      Process.demonitor(ref, [:flush])
      :ok
    end
  end

  defp cleanup(guardian, worker, baseline) do
    if is_pid(guardian) and Process.alive?(guardian), do: Process.exit(guardian, :kill)
    if is_pid(worker) and Process.alive?(worker), do: Process.exit(worker, :kill)

    case await_ledger_idle() do
      :idle ->
        assert crank_sessions() == baseline

      :busy ->
        flunk("Coordinator ledger did not become idle during cleanup")
    end
  end

  defp await_ledger_idle(remaining \\ 10_000)

  defp await_ledger_idle(remaining) when remaining > 0 do
    Coordinator.exec(fn -> :ok end)
    :idle
  rescue
    ArgumentError ->
      :erlang.yield()
      await_ledger_idle(remaining - 1)
  catch
    _, _ -> :busy
  end

  defp await_ledger_idle(0), do: :busy

  defp sha256(text) do
    Base.encode16(:crypto.hash(:sha256, text), case: :lower)
  end
end

defmodule Crank.PurityTrace.CoordinatorLedgerTest.MetaOracle do
  @moduledoc false

  def open(mfas) do
    collector = spawn(fn -> collect([]) end)
    session = :trace.session_create(:crank_meta_oracle, collector, [])

    Enum.each(mfas, fn mfa ->
      1 = :trace.function(session, mfa, true, [:meta])
    end)

    %{session: session, collector: collector}
  end

  def close(%{session: session, collector: collector}) do
    _ = :trace.session_destroy(session)
    Process.exit(collector, :kill)
    :ok
  end

  def flush(%{session: session, collector: collector}, _subject) do
    ref = :trace.delivered(session, :all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      1_000 -> raise "meta oracle :trace.delivered/2 did not confirm"
    end

    send(collector, {:done, self()})

    receive do
      {:traces, msgs} -> msgs
    after
      1_000 -> raise "meta oracle collector did not reply"
    end
  end

  defp collect(acc) do
    receive do
      {:trace, pid, :call, payload} ->
        collect([{:trace, pid, :call, payload} | acc])

      {:trace_ts, pid, :call, payload, _} ->
        collect([{:trace, pid, :call, payload} | acc])

      {:done, from} ->
        send(from, {:traces, Enum.reverse(acc)})

      _other ->
        collect(acc)
    end
  end
end
