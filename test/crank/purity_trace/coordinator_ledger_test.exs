defmodule Crank.PurityTrace.CoordinatorLedgerTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.Guardian
  alias Crank.PurityTrace.CoordinatorLedgerTest.DestroyObserver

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
               Coordinator.open(op, g, tracer, [:rand], worker)

      assert crank_sessions() == baseline

      assert {:ok, _session, 1} =
               via(g, fn -> Coordinator.open(op, g, tracer, [:rand], worker) end)

      assert length(crank_sessions()) == length(baseline) + 1

      op2 = make_ref()
      worker2 = hung_worker(false)

      assert {:error, :guardian_busy} =
               via(g, fn -> Coordinator.open(op2, g, tracer, [:rand], worker2) end)

      assert length(crank_sessions()) == length(baseline) + 1

      other = guardian_proxy()

      assert {:error, :not_owner} =
               via(other, fn -> Coordinator.open(op, g, tracer, [:rand], worker) end)

      assert {:error, :wrong_ref} =
               via(g, fn -> Coordinator.close(make_ref(), g) end)

      assert :ok = Coordinator.close(op, g)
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
                 Coordinator.open(op, g, tracer, @arm_failure_forbidden, worker)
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
               via(g, fn -> Coordinator.open(op, g, tracer, [:rand], worker) end)

      sessions_after_open = crank_sessions()
      next = hung_worker(false)

      assert {:error, :prior_alive} =
               via(g, fn -> Coordinator.replace(op, g, 1, worker, next) end)

      assert crank_sessions() == sessions_after_open
      assert Process.alive?(worker)
      assert Process.alive?(next)

      Process.exit(worker, :kill)
      await_dead(worker)

      assert {:ok, 2} = via(g, fn -> Coordinator.replace(op, g, 1, worker, next) end)
      assert :ok = Coordinator.close(op, g)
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
               via(g, fn -> Coordinator.open(op, g, tracer, [:rand], worker) end)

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
               via(ga, fn -> Coordinator.open(opa, ga, tracer, [:rand], wa) end)

      sessions_with_a = crank_sessions()

      assert {:raise, :error, _reason, stack} =
               via(gb, fn ->
                 Coordinator.open(opb, gb, tracer, @arm_failure_forbidden, wb)
               end)

      {Crank.PurityTrace.Coordinator, :arm_pattern, _, _} = hd(stack)

      assert Process.whereis(Coordinator) == coordinator
      assert crank_sessions() == sessions_with_a

      assert_raise ArgumentError, ~r/ledger entry is owned/, fn ->
        Coordinator.exec(fn -> :ok end)
      end

      assert :ok = Coordinator.close(opa, ga)
      barrier()
      assert crank_sessions() == baseline
    after
      cleanup(ga, wa, baseline)
      cleanup(gb, wb, baseline)
    end
  end

  test "Guardian FSM rejects replace before local retired attestation" do
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    {:ok, g, op} = Guardian.start(self())
    heap = div(10_000_000, :erlang.system_info(:wordsize))

    try do
      {_session, worker, 1} =
        Guardian.setup(g, self(), [:rand], fn -> :ok end, heap, false)

      sessions = crank_sessions()
      assert {:error, :not_retired} = Guardian.replace(g, fn -> :ok end, heap, false)
      assert crank_sessions() == sessions
      assert Process.alive?(worker)
      assert :ok = Coordinator.close(op, g)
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
      send(g, {:req, tracer, fn -> Coordinator.open(op, g, tracer, [:rand], worker) end})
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

  test "exec/2 keeps the 30_000 default and runs when the ledger is empty" do
    source = File.read!("lib/crank/purity_trace.ex")
    assert source =~ "def exec(fun, timeout \\\\ 30_000)"
    assert :ok = Coordinator.exec(fn -> :ok end)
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
    barrier_if_possible()

    extras = crank_sessions() -- baseline

    Enum.each(extras, fn session ->
      try do
        :trace.session_destroy(session)
      rescue
        ArgumentError -> :ok
      end
    end)
  end

  defp barrier_if_possible do
    Coordinator.exec(fn -> :ok end)
  catch
    _, _ -> :ok
  end

  defp sha256(text) do
    Base.encode16(:crypto.hash(:sha256, text), case: :lower)
  end
end

defmodule Crank.PurityTrace.CoordinatorLedgerTest.DestroyObserver do
  @moduledoc false

  def open do
    collector = spawn(fn -> collect([]) end)
    observer = :trace.session_create(:crank_ledger_observer, collector, [])

    1 =
      :trace.function(observer, {:trace, :session_destroy, 1}, [{:_, [], [{:return_trace}]}], [
        :meta
      ])

    %{observer: observer, collector: collector}
  end

  def close(%{observer: observer, collector: collector}) do
    _ = :trace.session_destroy(observer)
    Process.exit(collector, :kill)
    :ok
  end

  def count(%{observer: observer, collector: collector}, coordinator) do
    ref = :trace.delivered(observer, :all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      1_000 -> raise "destroy observer :trace.delivered/2 did not confirm"
    end

    send(collector, {:done, self()})

    messages =
      receive do
        {:traces, msgs} -> msgs
      after
        1_000 -> raise "destroy observer collector did not reply"
      end

    {attempts, trues, falses} =
      Enum.reduce(messages, {0, 0, 0}, fn
        {:trace, ^coordinator, :call, {:trace, :session_destroy, [_session]}}, {a, t, f} ->
          {a + 1, t, f}

        {:trace, ^coordinator, :return_from, {:trace, :session_destroy, 1}, true}, {a, t, f} ->
          {a, t + 1, f}

        {:trace, ^coordinator, :return_from, {:trace, :session_destroy, 1}, false}, {a, t, f} ->
          {a, t, f + 1}

        _, acc ->
          acc
      end)

    %{attempts: attempts, trues: trues, falses: falses}
  end

  defp collect(acc) do
    receive do
      {:trace, pid, :call, payload} ->
        collect([{:trace, pid, :call, payload} | acc])

      {:trace, pid, :return_from, mfa, return} ->
        collect([{:trace, pid, :return_from, mfa, return} | acc])

      {:trace_ts, pid, :call, payload, _} ->
        collect([{:trace, pid, :call, payload} | acc])

      {:trace_ts, pid, :return_from, mfa, return, _} ->
        collect([{:trace, pid, :return_from, mfa, return} | acc])

      {:done, from} ->
        send(from, {:traces, Enum.reverse(acc)})
    end
  end
end
