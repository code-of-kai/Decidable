defmodule Crank.PurityTrace.CoordinatorLedgerTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.CoordinatorLedgerTest.MetaOracle
  alias Crank.PurityTrace.Guardian
  alias Crank.PurityTrace.Session
  alias Crank.PurityTraceTest.DestroyObserver

  @public_tail_sha256 "86a235bffb2f8affedccce58afe69441bc08e7d1ff5c1615b64942c4e4639d0f"
  @arm_failure_forbidden [{DateTime, "utc_now", 0}]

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

      assert {:error, :not_owner} =
               Coordinator.open(coordinator, op, g, tracer, [:rand], worker)

      assert crank_sessions() == baseline

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      assert length(crank_sessions()) == length(baseline) + 1

      op2 = make_ref()
      worker2 = hung_worker(false)

      assert {:error, :guardian_busy} =
               via(g, fn -> Coordinator.open(coordinator, op2, g, tracer, [:rand], worker2) end)

      assert length(crank_sessions()) == length(baseline) + 1

      other = guardian_proxy()

      assert {:error, :not_owner} =
               via(other, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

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
                 Coordinator.open(coordinator, op, g, tracer, @arm_failure_forbidden, worker)
               end)

      assert match?(%FunctionClauseError{}, reason) or reason == :function_clause

      {Crank.PurityTrace.Coordinator, :arm_pattern, _, _} = hd(stack)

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

  test "premature replace is rejected with no session churn" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    observer = DestroyObserver.open()

    try do
      tracer = self()

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      sessions_after_open = crank_sessions()
      next = hung_worker(false)

      assert {:error, :prior_alive} =
               via(g, fn -> Coordinator.replace(coordinator, op, g, 1, worker, next) end)

      assert crank_sessions() == sessions_after_open
      assert Process.alive?(worker)
      assert Process.alive?(next)

      Process.exit(worker, :kill)
      await_dead(worker)

      assert {:ok, 2} = via(g, fn -> Coordinator.replace(coordinator, op, g, 1, worker, next) end)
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

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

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

      assert {:ok, _session, 1} =
               via(ga, fn -> Coordinator.open(coordinator, opa, ga, tracer, [:rand], wa) end)

      sessions_with_a = crank_sessions()

      assert {:raise, :error, _reason, stack} =
               via(gb, fn ->
                 Coordinator.open(coordinator, opb, gb, tracer, @arm_failure_forbidden, wb)
               end)

      {Crank.PurityTrace.Coordinator, :arm_pattern, _, _} = hd(stack)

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

  test "C1-to-C2: in-flight Guardian cannot mutate the successor Coordinator" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {_session, _worker, 1} =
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

      Process.exit(coordinator, :kill)
      new_coord = await_coordinator_restart(coordinator)
      assert new_coord != coordinator
      assert :sys.get_state(new_coord).ops == %{}

      assert catch_exit(
               Coordinator.open(coordinator, make_ref(), g, self(), [:rand], hung_worker(false))
             )

      assert :sys.get_state(new_coord).ops == %{}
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
      {_session, worker, 1} =
        Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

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
        {:req, tracer, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end}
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

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      Process.exit(worker, :kill)
      await_dead(worker)
      next = hung_worker(false)

      assert {:ok, 2} =
               via(g, fn -> Coordinator.replace(coordinator, op, g, 1, worker, next) end)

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

  test "open monitors Guardian before session_create (meta-trace order)" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    oracle = MetaOracle.open([{:erlang, :monitor, 2}, {:trace, :session_create, 3}])
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()

    try do
      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      assert :ok = Coordinator.close(coordinator, op, g)
      barrier()

      messages = MetaOracle.flush(oracle, coordinator)

      relevant =
        Enum.filter(messages, fn
          {:trace, ^coordinator, :call, {:erlang, :monitor, [:process, ^g]}} ->
            true

          {:trace, ^coordinator, :call,
           {:trace, :session_create, [:crank_purity_trace, ^tracer, []]}} ->
            true

          _ ->
            false
        end)

      assert [
               {:trace, ^coordinator, :call, {:erlang, :monitor, [:process, ^g]}},
               {:trace, ^coordinator, :call,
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
      {_session, worker, 1} =
        Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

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

  test "invalid stored session schedules one retry timer; restore completes close" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    g = guardian_proxy()
    worker = hung_worker(false)
    op = make_ref()
    tracer = self()
    observer = DestroyObserver.open()

    try do
      assert {:ok, session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      Process.put({:opened_session, op}, session)

      :sys.replace_state(coordinator, fn state ->
        update_in(state.ops[op], fn entry -> %{entry | session: {:invalid_session, op}} end)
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
      assert delays == [10, 20, 40]

      :sys.replace_state(coordinator, fn state ->
        update_in(state.ops[op], fn entry -> %{entry | session: session} end)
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
      restore_session(coordinator, op, Process.get({:opened_session, op}))
      Process.delete({:opened_session, op})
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
      assert {:ok, session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, tracer, [:rand], worker) end)

      Process.put({:opened_session, op}, session)

      :sys.replace_state(coordinator, fn state ->
        update_in(state.ops[op], fn entry -> %{entry | session: {:invalid_session, op}} end)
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
        update_in(state.ops[op], fn entry -> %{entry | session: session} end)
      end)

      assert {^close_ref, :ok} = await_reply(close_ref)
      assert {^join_ref, :ok} = await_reply(join_ref)
      barrier()
      assert crank_sessions() == baseline

      counts = DestroyObserver.count(observer, coordinator)
      assert counts.trues == 1
      assert counts.falses == 0
    after
      restore_session(coordinator, op, Process.get({:opened_session, op}))
      Process.delete({:opened_session, op})
      DestroyObserver.close(observer)
      cleanup(g, worker, baseline)
    end
  end

  test "Coordinator :kill during active worker restarts empty with no orphans" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    observer = DestroyObserver.open()
    assert DestroyObserver.count(observer, coordinator).attempts == 0
    {:ok, g, _op} = Guardian.start(self(), coordinator)
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {_session, worker, 1} =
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

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(coordinator, op, g, closer, [:rand], worker) end)

      :sys.replace_state(coordinator, fn state ->
        update_in(state.ops[op], fn entry -> %{entry | session: {:invalid_session, op}} end)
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

  test "worker is linked through adoption and unlinked before execution" do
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
      assert_receive {:setup_done, {_session, ^worker, 1}}, 1_000
      {:links, after_links} = Process.info(worker, :links)
      refute g in after_links, "worker must be unlinked after adoption, before :start"
      send(caller, {:close, parent})
      assert_receive {:closed, :ok}, 1_000
      barrier()
      assert crank_sessions() == baseline
    after
      :sys.resume(coordinator)

      try do
        :erlang.trace(g, false, [:procs])
      rescue
        ArgumentError -> :ok
      end

      if Process.alive?(caller), do: send(caller, :stop)
      cleanup(g, nil, baseline)
    end
  end

  defp request_tag({:exec, _}), do: :exec
  defp request_tag({:open, _, _, _, _, _}), do: :open
  defp request_tag({:replace, _, _, _, _, _}), do: :replace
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
    flunk("Coordinator did not restart after kill of #{inspect(old)}")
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

  defp restore_session(coordinator, op, session) do
    if is_pid(coordinator) and Process.alive?(coordinator) and session != nil do
      try do
        :sys.replace_state(coordinator, fn state ->
          case Map.get(state.ops, op) do
            nil -> state
            _ -> update_in(state.ops[op], fn entry -> %{entry | session: session} end)
          end
        end)
      catch
        _, _ -> :ok
      end
    else
      :ok
    end
  end

  defp await_mailbox(pid, remaining) when remaining > 0 do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n > 0 ->
        :ok

      _ ->
        :erlang.yield()
        await_mailbox(pid, remaining - 1)
    end
  end

  defp await_mailbox(pid, 0) do
    flunk("Coordinator #{inspect(pid)} mailbox did not receive the gated call")
  end

  defp hung_worker(trap_exit?) do
    spawn(fn ->
      if trap_exit?, do: Process.flag(:trap_exit, true)

      receive do
        :never -> :ok
      end
    end)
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
        extras = crank_sessions() -- baseline

        Enum.each(extras, fn session ->
          try do
            :trace.session_destroy(session)
          rescue
            ArgumentError -> :ok
          end
        end)

      :busy ->
        :ok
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
