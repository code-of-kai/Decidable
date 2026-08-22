defmodule Crank.PurityTrace.SessionSequenceTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace
  alias Crank.PurityTrace.Coordinator
  alias Crank.PurityTrace.Session
  alias Crank.PurityTrace.SessionSequenceTest.LifecycleObserver
  alias Crank.PurityTraceTest.DestroyObserver

  @rand_only [:rand]
  @datetime_only [{DateTime, :utc_now, :_}]
  @closed [forbidden_modules: @rand_only]

  defp seq(initial, events, step, opts \\ @closed) do
    Session.trace_sequence(initial, events, step, opts)
  end

  defp add(current, event), do: {:cont, current + event}

  describe "empty sequence" do
    test "returns {:ok, initial, [initial]} without creating a session" do
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()

      try do
        assert {:ok, :init, [:init]} = seq(:init, [], fn current, _event -> {:cont, current} end)
        assert LifecycleObserver.delivered_count(observer) == 0

        messages = LifecycleObserver.flush(observer)

        assert %{creates: 0, destroys: 0, attaches: 0, arms: 0} =
                 LifecycleObserver.count_subject(messages, coordinator, self())
      after
        LifecycleObserver.close(observer)
      end
    end

    test "skips validate_allow! so a malformed :allow list is ignored" do
      assert {:ok, :init, [:init]} =
               seq(:init, [], fn current, _event -> {:cont, current} end, allow: [:not_a_tuple])
    end

    test "emits no :allow telemetry" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:crank, :suppression]])

      try do
        assert {:ok, 0, [0]} =
                 seq(0, [], &add/2,
                   forbidden_modules: @rand_only,
                   allow: [{:rand, :_, :_, reason: "unused"}]
                 )

        refute_received {[:crank, :suppression], ^ref, _, _}
      after
        :telemetry.detach(ref)
      end
    end
  end

  describe "successful scan" do
    test "parent prefix includes the initial machine" do
      assert {:ok, 6, [0, 1, 3, 6]} = seq(0, [1, 2, 3], &add/2)
    end

    test "N=10 and N=100 stay current-only in the worker; prefix keeps initial" do
      for n <- [10, 100] do
        events = Enum.to_list(1..n)
        expected = [0 | Enum.scan(events, 0, &(&1 + &2))]
        last = List.last(expected)
        assert {:ok, ^last, ^expected} = seq(0, events, &add/2)
        assert last == div(n * (n + 1), 2)
      end
    end
  end

  describe "first-terminal halt" do
    test "[:ok, :bad, :later] tagged outcomes halt at :bad and do not run :later" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))

          case event do
            :ok -> {:cont, current + 1}
            :bad -> {:halt, :invalid}
            :later -> {:cont, current + 100}
          end
        end

        assert {:halt, :invalid, prefix, _trace, :bad} = seq(0, [:ok, :bad, :later], step)
        assert prefix == [0, 1]
        assert Agent.get(counter, & &1) == 2
      after
        Agent.stop(counter)
      end
    end

    test "invalid step result raises ArgumentError, skips :later, and destroys the session" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))

          case event do
            :ok -> {:cont, current + 1}
            :bad -> :not_a_decision
            :later -> {:cont, current + 100}
          end
        end

        assert_raise ArgumentError, ~r/must return \{:cont, next\} or \{:halt, payload\}/, fn ->
          seq(0, [:ok, :bad, :later], step)
        end

        assert Agent.get(counter, & &1) == 2

        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
        Agent.stop(counter)
      end
    end

    test "impurity outranks halt" do
      step = fn current, event ->
        if event == :bad do
          _ = DateTime.utc_now()
          {:halt, :should_not_surface}
        else
          {:cont, current + 1}
        end
      end

      assert {:impurity, violations, prefix, trace, :bad} =
               seq(0, [:ok, :bad, :later], step, forbidden_modules: @datetime_only)

      assert prefix == [0, 1]

      assert Enum.any?(violations, fn v ->
               v.code == "CRANK_PURITY_007" and v.violating_call.module == DateTime
             end)

      assert Enum.any?(trace, fn
               {:call, {DateTime, _, _}} -> true
               _ -> false
             end)
    end
  end

  describe "stop at first failure" do
    test "impurity prefix includes initial and excludes the failing turn" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))

          if event == :bad do
            _ = DateTime.utc_now()
            {:cont, current}
          else
            {:cont, current + 1}
          end
        end

        assert {:impurity, violations, prefix, trace, :bad} =
                 seq(0, [:a, :b, :bad, :c], step, forbidden_modules: @datetime_only)

        assert prefix == [0, 1, 2]
        assert Agent.get(counter, & &1) == 3

        assert Enum.any?(violations, fn v ->
                 v.code == "CRANK_PURITY_007" and v.violating_call.module == DateTime
               end)

        assert Enum.any?(trace, fn
                 {:call, {DateTime, _, _}} -> true
                 _ -> false
               end)
      after
        Agent.stop(counter)
      end
    end

    test "impurity on the first event keeps only the initial machine" do
      assert {:impurity, [_ | _], [:unused], _trace, :e} =
               seq(:unused, [:e], fn _current, _event -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only
               )
    end

    test "timeout prefix includes initial and excludes the exhausting turn" do
      tight_loop = fn f -> f.(f) end

      step = fn current, event ->
        if event == :hang do
          tight_loop.(tight_loop)
        else
          {:cont, current + 1}
        end
      end

      assert {:resource_exhausted, :timeout, [0, 1], _trace, :hang} =
               seq(0, [:ok, :hang, :later], step, timeout: 100, forbidden_modules: @rand_only)
    end

    test "heap exhaustion prefix includes initial and excludes the exhausting turn" do
      step = fn current, event ->
        if event == :blow do
          Enum.to_list(1..10_000_000)
        else
          {:cont, current + 1}
        end
      end

      assert {:resource_exhausted, :heap, [0, 1], _trace, :blow} =
               seq(0, [:ok, :blow, :later], step,
                 max_heap_size: 200_000,
                 timeout: 5_000,
                 forbidden_modules: @rand_only
               )
    end

    test "worker throw destroys the session and does not run later events" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))
          if event == :boom, do: throw(:nope), else: {:cont, current + 1}
        end

        assert catch_throw(seq(0, [:ok, :boom, :later], step)) == :nope
        assert Agent.get(counter, & &1) == 2

        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert counts.attaches == 2
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
        Agent.stop(counter)
      end
    end

    test "worker exit destroys the session and does not run later events" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))
          if event == :boom, do: exit(:nope), else: {:cont, current + 1}
        end

        assert catch_exit(seq(0, [:ok, :boom, :later], step)) == :nope
        assert Agent.get(counter, & &1) == 2

        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert counts.attaches == 2
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
        Agent.stop(counter)
      end
    end

    test "worker raise still 1/1 destroy and zero surviving workers" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()

      try do
        step = fn current, event ->
          Agent.update(counter, &(&1 + 1))
          if event == :boom, do: raise("boom"), else: {:cont, current + 1}
        end

        assert_raise RuntimeError, "boom", fn ->
          seq(0, [:ok, :boom, :later], step)
        end

        assert Agent.get(counter, & &1) == 2

        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert counts.attaches == 2
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
        Agent.stop(counter)
      end
    end
  end

  describe "lifecycle" do
    test "nonempty sequence is one create, two arms, N attaches, N delivered, one true destroy" do
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()
      events = [:a, :b, :c, :d]

      try do
        assert {:ok, 4, [0, 1, 2, 3, 4]} =
                 seq(0, events, fn current, _event -> {:cont, current + 1} end)

        assert LifecycleObserver.delivered_count(observer) == 4

        messages = LifecycleObserver.flush(observer)

        assert %{creates: 1, destroys: 1, attaches: 4, arms: 2, workers: workers} =
                 LifecycleObserver.count_subject(messages, coordinator, self())

        assert MapSet.size(MapSet.new(workers)) == 4
        assert Enum.all?(workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
      end
    end

    test "create is paired with destroy on the raw Vault after a normal return" do
      coordinator = Process.whereis(Coordinator)
      %{vault: %{pid: vault}} = :sys.get_state(coordinator)
      observer = LifecycleObserver.open()

      try do
        assert {:ok, 1, [0, 1]} = seq(0, [:e], fn current, _event -> {:cont, current + 1} end)
        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert counts.create_caller == vault
        assert counts.destroy_caller == vault
        assert counts.attach_caller == vault
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
      end
    end
  end

  describe "allow telemetry" do
    test "emits once per allow entry per attempted event, not once per session" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:crank, :suppression]])

      allow = [
        {:rand, :_, :_, reason: "a"},
        {DateTime, :_, :_, reason: "b"}
      ]

      try do
        assert {:ok, 6, [0, 1, 3, 6]} =
                 seq(0, [1, 2, 3], &add/2, forbidden_modules: @rand_only, allow: allow)

        events =
          for _ <- 1..6 do
            assert_receive {[:crank, :suppression], ^ref, %{count: 1}, meta}
            assert meta.layer == :c
            meta
          end

        refute_received {[:crank, :suppression], ^ref, _, _}
        assert length(events) == 6
      after
        :telemetry.detach(ref)
      end
    end

    test "malformed :allow on a nonempty sequence still raises ArgumentError" do
      assert_raise ArgumentError, ~r/must be \{module/, fn ->
        seq(:init, [:e], fn current, _event -> {:cont, current} end, allow: [:not_a_tuple])
      end
    end
  end

  describe "setup-validation and arm-failure isolation" do
    @arm_failure_forbidden [{DateTime, :crank_no_such_function, 0}]

    test "invalid string target: no session, no worker, then a clean trace succeeds" do
      assert_validation_failure(fn ->
        seq(0, [:e], fn current, _event -> {:cont, current + 1} end,
          forbidden_modules: ["not_a_module"]
        )
      end)
    end

    test "invalid map target on trace/2: no session, no worker, then a clean trace succeeds" do
      assert_validation_failure(fn ->
        Session.trace(fn -> 1 end, forbidden_modules: [%{}])
      end)
    end

    test "arm failure on one-event sequence: worker DOWN, session destroyed, then a clean trace succeeds" do
      assert_arm_failure(fn ->
        seq(0, [:e], fn current, _event -> {:cont, current + 1} end,
          forbidden_modules: @arm_failure_forbidden
        )
      end)
    end

    test "arm failure on trace/2: worker DOWN, session destroyed, then a clean trace succeeds" do
      assert_arm_failure(fn ->
        Session.trace(fn -> 1 end, forbidden_modules: @arm_failure_forbidden)
      end)
    end

    test "invalid timeout: FunctionClauseError, worker dead, no leftover DOWN, session destroyed" do
      {raised, spawned, counts} =
        invoke_with_lifecycle(fn ->
          Session.trace(
            fn ->
              Process.sleep(100)
              :ok
            end,
            forbidden_modules: [:rand],
            timeout: :invalid
          )
        end)

      assert_original_function_clause(raised)
      assert_stack_origin(raised, :start_worker_deadline!)
      assert counts.creates == 1
      assert counts.destroys == 1
      %{owners: owners, workers: workers} = spawned
      [owner] = owners
      assert length(workers) == 2
      assert Process.alive?(owner) == false
      refute_receive {:DOWN, _, :process, ^owner, _}, 100

      Enum.each(workers, fn child ->
        assert Process.alive?(child) == false
        refute_receive {:DOWN, _, :process, ^child, _}, 100
      end)
    end
  end

  describe "caller and Guardian :kill integration" do
    test "caller :kill after handshake: trace/2, first sequence, later sequence" do
      for _ <- 1..3 do
        assert_kill_integration(:caller, &hang_trace/1, handshakes: 1)
        assert_kill_integration(:caller, &hang_first_sequence/1, handshakes: 1)
        assert_kill_integration(:caller, &hang_later_sequence/1, handshakes: 2)
      end
    end

    test "Guardian :kill after handshake: trace/2, first sequence, later sequence" do
      for _ <- 1..3 do
        assert_kill_integration(:guardian, &hang_trace/1, handshakes: 1)
        assert_kill_integration(:guardian, &hang_first_sequence/1, handshakes: 1)
        assert_kill_integration(:guardian, &hang_later_sequence/1, handshakes: 2)
      end
    end
  end

  describe "Coordinator setup batching" do
    test "trace/2 is two Coordinator trips: open plus close" do
      calls = coordinator_call_counts(fn -> Session.trace(fn -> 1 + 1 end, @closed) end)
      assert calls == %{open: 1, close: 1}
    end

    test "one-event sequence matches trace/2 Coordinator trip count" do
      sequence_calls =
        coordinator_call_counts(fn ->
          seq(0, [:e], fn current, _event -> {:cont, current + 1} end)
        end)

      trace_calls = coordinator_call_counts(fn -> Session.trace(fn -> 1 end, @closed) end)
      assert sequence_calls == %{open: 1, close: 1}
      assert trace_calls == %{open: 1, close: 1}
    end

    test "four-event sequence is one batched setup, three later attaches, one destroy" do
      calls =
        coordinator_call_counts(fn ->
          seq(0, [:a, :b, :c, :d], fn current, _event -> {:cont, current + 1} end)
        end)

      assert calls == %{open: 1, replace: 3, close: 1}
    end
  end

  describe "singleton parity" do
    test "one event matches Session.trace/2 verdicts" do
      opts = @closed
      assert {:ok, 4, []} = Session.trace(fn -> 2 + 2 end, opts)

      assert {:ok, 4, [:unused, 4]} =
               seq(:unused, [:e], fn _current, _event -> {:cont, 2 + 2} end, opts)

      assert {:impurity, vs1, _trace1} =
               Session.trace(fn -> DateTime.utc_now() end, forbidden_modules: @datetime_only)

      assert {:impurity, vs2, [:unused], _trace2, :e} =
               seq(:unused, [:e], fn _current, _event -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only
               )

      assert Enum.map(vs1, & &1.code) == Enum.map(vs2, & &1.code)
    end
  end

  describe "allocation mutant-kill" do
    test "isolated current-only worker heap stays flat; same-scope hd(acc) is >= 5x at N=200" do
      n = 200
      pad = :binary.copy("p", 256)

      make = fn visit ->
        %{visit_seq: visit, pad: pad, extra: List.duplicate(visit, 8)}
      end

      history = Enum.map(1..n, make)
      current = make.(n)

      isolated_fun =
        (fn current ->
           fn -> current.visit_seq end
         end).(current)

      acc = history
      captured_fun = fn -> hd(acc).visit_seq end

      isolated_heap = worker_heap_at_spawn(isolated_fun)
      captured_heap = worker_heap_at_spawn(captured_fun)

      assert captured_heap >= isolated_heap * 5,
             "expected captured history heap #{captured_heap} >= 5x isolated #{isolated_heap}"

      parent = self()

      step = fn current, event ->
        {:total_heap_size, heap} = Process.info(self(), :total_heap_size)
        send(parent, {:worker_heap, current.visit_seq, heap})
        {:cont, %{current | visit_seq: current.visit_seq + 1, extra: List.duplicate(event, 8)}}
      end

      initial = make.(0)
      events = Enum.to_list(1..n)

      assert {:ok, last, prefix} = seq(initial, events, step)
      assert last.visit_seq == n
      assert length(prefix) == n + 1
      assert hd(prefix).visit_seq == 0

      heaps =
        for _ <- 1..n do
          assert_receive {:worker_heap, _visit, heap}, 1_000
          heap
        end

      refute_received {:worker_heap, _, _}

      first = hd(heaps)
      last_heap = List.last(heaps)

      assert last_heap < first * 2,
             "sequence worker heap grew: first=#{first} last=#{last_heap} (history leaked into spawn env)"
    end
  end

  describe "engine surface" do
    test "trace_sequence/4 exists; trace_reduce/4 does not" do
      assert function_exported?(Session, :trace_sequence, 4)
      refute function_exported?(Session, :trace_reduce, 4)
      refute function_exported?(Session, :trace_reduce, 3)
    end

    test "PurityTrace facade and Crank Boundary exports are unchanged" do
      assert PurityTrace.__info__(:functions) == [
               default_forbidden_targets: 0,
               trace_pure: 1,
               trace_pure: 2
             ]

      [boundaries] = Keyword.get_values(Crank.module_info(:attributes), Boundary)
      [boundary] = boundaries
      exports = boundary.opts[:exports]

      assert Enum.any?(exports, fn
               mod when is_atom(mod) -> Module.split(mod) == ["PurityTrace"]
               _ -> false
             end)

      refute Enum.any?(exports, fn
               {mod, []} when is_atom(mod) -> Module.split(mod) == ["PurityTrace"]
               _ -> false
             end)

      refute Session in exports
      refute Crank.PurityTrace.Session in exports
      refute Crank.PurityTrace.Guardian in exports
    end

    test "PropertyTest N events share one session, N workers, N+1 Coordinator trips" do
      coordinator = Process.whereis(Coordinator)
      observer = LifecycleObserver.open()
      machine = Crank.new(Crank.Examples.Turnstile)
      events = [:coin, :push, :coin, :push]

      try do
        calls =
          coordinator_call_counts(fn ->
            assert {:ok, machines} =
                     Crank.PropertyTest.turn_traced(machine, events, @closed)

            assert length(machines) == 5
            assert hd(machines).state == :locked
          end)

        assert calls == %{open: 1, replace: 3, close: 1}
        messages = LifecycleObserver.flush(observer)
        counts = LifecycleObserver.count_subject(messages, coordinator, self())
        assert counts.creates == 1
        assert counts.destroys == 1
        assert counts.attaches == 4
        assert MapSet.size(MapSet.new(counts.workers)) == 4
        assert Enum.all?(counts.workers, fn worker -> not Process.alive?(worker) end)
      after
        LifecycleObserver.close(observer)
      end
    end

    test "PropertyTest empty events perform zero trace work" do
      machine = Crank.new(Crank.Examples.Turnstile)

      calls =
        coordinator_call_counts(fn ->
          assert {:ok, [^machine]} = Crank.PropertyTest.turn_traced(machine, [])
        end)

      assert calls == %{}
    end
  end

  defp assert_validation_failure(fun) do
    {raised, spawned, counts} = invoke_with_lifecycle(fun)
    assert spawned.owners == []
    assert spawned.workers == []
    assert_argument_error(raised, "invalid forbidden trace target")
    assert_stack_origin(raised, :normalize_forbidden_target!)
    assert counts.creates == 0
    assert counts.destroys == 0
  end

  defp assert_arm_failure(fun) do
    {raised, spawned, counts} = invoke_with_lifecycle(fun)
    assert_argument_error(raised, "matched no runtime-observable function")
    assert_stack_origin(raised, :validate_arm_result!)
    assert counts.creates == 1
    assert counts.destroys == 1
    [owner] = spawned.owners
    assert length(spawned.workers) == 2
    assert Process.alive?(owner) == false
    refute_receive {:DOWN, _, :process, ^owner, _}, 100

    Enum.each(spawned.workers, fn child ->
      assert Process.alive?(child) == false
      refute_receive {:DOWN, _, :process, ^child, _}, 100
    end)
  end

  defp invoke_with_lifecycle(fun) do
    coordinator = Process.whereis(Coordinator)
    mon = Process.monitor(coordinator)
    observer = LifecycleObserver.open()

    try do
      {raised, %{owners: owners, workers: workers}} =
        with_spawn_tracer(fn ->
          try do
            fun.()
            flunk("expected FunctionClauseError")
          catch
            kind, reason -> {kind, reason, __STACKTRACE__}
          end
        end)

      Enum.each(owners ++ workers, fn pid ->
        assert Process.alive?(pid) == false
      end)

      assert Process.whereis(Coordinator) == coordinator
      refute_received {:DOWN, ^mon, :process, ^coordinator, _}

      messages = LifecycleObserver.flush(observer)
      counts = LifecycleObserver.count_subject(messages, coordinator, self())
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, @closed)
      {raised, %{owners: owners, workers: workers}, counts}
    after
      Process.demonitor(mon, [:flush])
      LifecycleObserver.close(observer)
    end
  end

  defp assert_original_function_clause({:error, %FunctionClauseError{}, _stack}), do: :ok
  defp assert_original_function_clause({:error, :function_clause, _stack}), do: :ok

  defp assert_original_function_clause(other) do
    flunk(
      "expected original {:error, %FunctionClauseError{}} or {:error, :function_clause} with stack, got: #{inspect(other)}"
    )
  end

  defp assert_argument_error({:error, %ArgumentError{message: message}, _stack}, expected) do
    assert message =~ expected
  end

  defp assert_argument_error(other, expected) do
    flunk("expected ArgumentError containing #{inspect(expected)}, got: #{inspect(other)}")
  end

  defp assert_stack_origin({_kind, _reason, stack}, :validate_arm_result!) do
    {Crank.PurityTrace.Vault, :validate_arm_result!, _, _} = hd(stack)
  end

  defp assert_stack_origin({_kind, _reason, stack}, fun) when is_list(stack) do
    {top_mod, _top_fun, _arity, _info} = hd(stack)

    refute top_mod in [GenServer, Crank.PurityTrace.Coordinator],
           "setup failure originated in #{inspect(top_mod)}, not Session.#{fun}/_"

    {Crank.PurityTrace.Session, first_session_fun, _, _} =
      Enum.find(stack, fn
        {Crank.PurityTrace.Session, _, _, _} -> true
        _ -> false
      end)

    assert first_session_fun == fun,
           "top Session frame was #{inspect(first_session_fun)}, expected #{inspect(fun)}"
  end

  defp with_spawn_tracer(fun) do
    caller = self()
    collector = spawn(fn -> spawn_collect_loop([]) end)

    try do
      1 = :erlang.trace(caller, true, [:procs, :set_on_spawn, {:tracer, collector}])

      raised =
        try do
          fun.()
        after
          :erlang.trace(caller, false, [:procs])
        end

      delivered = :erlang.trace_delivered(:all)

      receive do
        {:trace_delivered, :all, ^delivered} -> :ok
      after
        1_000 -> flunk(":erlang.trace_delivered/1 did not confirm spawn traces")
      end

      send(collector, {:done, caller})

      pairs =
        receive do
          {:spawns, pids} -> pids
        after
          1_000 -> flunk("spawn collector did not reply")
        end

      {owners, workers} = partition_spawns(pairs, caller)
      {raised, %{owners: owners, workers: workers}}
    after
      :erlang.trace(caller, false, [:procs])
      stop_collector(collector)
    end
  end

  defp stop_collector(collector) when is_pid(collector) do
    ref = Process.monitor(collector)
    Process.exit(collector, :kill)

    receive do
      {:DOWN, ^ref, :process, ^collector, _} -> :ok
    after
      1_000 ->
        flunk("spawn collector #{inspect(collector)} did not confirm DOWN after kill")
    end
  end

  defp spawn_collect_loop(acc) do
    receive do
      {:trace, from, :spawn, pid, _mfa} when is_pid(pid) ->
        spawn_collect_loop([{from, pid} | acc])

      {:trace, _pid, :exit, _reason} ->
        spawn_collect_loop(acc)

      {:done, from} ->
        send(from, {:spawns, Enum.reverse(acc)})
    end
  end

  defp partition_spawns(pairs, caller) do
    owners = for {^caller, pid} <- pairs, do: pid
    owner_set = MapSet.new(owners)
    workers = for {parent, pid} <- pairs, MapSet.member?(owner_set, parent), do: pid
    {owners, workers}
  end

  defp hang_trace(parent) do
    Session.trace(
      fn ->
        Process.flag(:trap_exit, true)
        send(parent, {:handshake, self()})

        receive do
          :never -> :ok
        end
      end,
      @closed
    )
  end

  defp hang_first_sequence(parent) do
    seq(0, [:e], fn current, _event ->
      Process.flag(:trap_exit, true)
      send(parent, {:handshake, self()})

      receive do
        :never -> :ok
      end

      {:cont, current + 1}
    end)
  end

  defp hang_later_sequence(parent) do
    seq(0, [:a, :b], fn current, event ->
      send(parent, {:handshake, self()})

      if event == :b do
        Process.flag(:trap_exit, true)

        receive do
          :never -> :ok
        end
      end

      {:cont, current + 1}
    end)
  end

  defp assert_kill_integration(kind, runner, opts) do
    handshakes = Keyword.fetch!(opts, :handshakes)
    coordinator = Process.whereis(Coordinator)
    baseline = crank_sessions()
    parent = self()
    observer = DestroyObserver.open()
    token = make_ref()
    collector = spawn(fn -> spawn_collect_loop([]) end)

    caller =
      spawn(fn ->
        receive do
          :go -> runner.(parent)
        end
      end)

    try do
      {guardian, workers, current} =
        arm_kill_probe(caller, collector, parent, handshakes, token)

      await_kill_targets(kind, caller, guardian, current)
      assert_dead_cluster(guardian, current, workers)
      refute_receive {:DOWN, _, :process, ^guardian, _}, 100
      refute_receive {:DOWN, _, :process, ^current, _}, 100
      assert_kill_ledger(coordinator, baseline, observer)
      assert {:ok, :clean, []} = Session.trace(fn -> :clean end, @closed)
    after
      disarm_kill_probe(caller, collector, token, observer, baseline)
    end
  end

  defp arm_kill_probe(caller, collector, parent, handshakes, token) do
    Process.put(token, [caller])
    1 = :erlang.trace(caller, true, [:procs, :set_on_spawn, {:tracer, collector}])
    send(caller, :go)

    handshake_workers =
      for _ <- 1..handshakes do
        assert_receive {:handshake, worker}, 1_000
        worker
      end

    delivered = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^delivered} -> :ok
    after
      1_000 -> flunk("kill-probe :erlang.trace_delivered/1 did not confirm")
    end

    send(collector, {:done, parent})

    pairs =
      receive do
        {:spawns, p} -> p
      after
        1_000 -> flunk("kill-probe spawn collector did not reply")
      end

    {owners, workers} = partition_spawns(pairs, caller)
    assert length(owners) == 1, "expected one Guardian, got: #{inspect(owners)}"
    [guardian] = owners
    current = List.last(handshake_workers)
    assert current in workers
    Process.put(token, [caller, guardian | workers])
    {guardian, workers, current}
  end

  defp await_kill_targets(kind, caller, guardian, current) do
    caller_ref = Process.monitor(caller)
    gref = Process.monitor(guardian)
    wref = Process.monitor(current)

    case kind do
      :caller -> Process.exit(caller, :kill)
      :guardian -> Process.exit(guardian, :kill)
    end

    assert_receive {:DOWN, ^gref, :process, ^guardian, _}, 1_000
    assert_receive {:DOWN, ^wref, :process, ^current, _}, 1_000
    assert_caller_kill_reason(kind, caller_ref, caller)
  end

  defp assert_caller_kill_reason(:caller, caller_ref, caller) do
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 1_000
  end

  defp assert_caller_kill_reason(:guardian, caller_ref, caller) do
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, reason}, 1_000

    assert reason == :killed,
           "Guardian :kill must surface exact :killed, got #{inspect(reason)}"
  end

  defp assert_dead_cluster(guardian, current, workers) do
    assert Process.alive?(guardian) == false
    assert Process.alive?(current) == false
    Enum.each(workers, fn w -> assert Process.alive?(w) == false end)
  end

  defp assert_kill_ledger(coordinator, baseline, observer) do
    assert crank_sessions() == baseline
    assert Process.whereis(Coordinator) == coordinator
    assert Process.alive?(coordinator)
    counts = DestroyObserver.count(observer, coordinator)
    assert counts.attempts == 1
    assert counts.trues == 1
    assert counts.falses == 0
  end

  defp disarm_kill_probe(caller, collector, token, observer, baseline) do
    stop_trace(caller)
    stop_collector(collector)

    for pid <- List.wrap(Process.get(token)) do
      if is_pid(pid) and Process.alive?(pid), do: Process.exit(pid, :kill)
    end

    Process.delete(token)
    DestroyObserver.close(observer)
    destroy_leftover_sessions(baseline)
  end

  defp stop_trace(caller) do
    :erlang.trace(caller, false, [:procs])
  rescue
    ArgumentError -> :ok
  end

  defp destroy_leftover_sessions(baseline) do
    case await_ledger_idle() do
      :idle ->
        extras = crank_sessions() -- baseline
        Enum.each(extras, &destroy_session_ignore/1)

      :busy ->
        :ok
    end
  end

  defp destroy_session_ignore(session) do
    :trace.session_destroy(session)
  rescue
    ArgumentError -> :ok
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

  defp crank_sessions do
    :trace.session_info(:all)
    |> List.wrap()
    |> Enum.filter(&match?({:crank_purity_trace, _}, &1))
  end

  defp coordinator_call_counts(fun) do
    coordinator = Process.whereis(Coordinator)
    collector = spawn_link(fn -> exec_collect_loop([]) end)
    :erlang.trace(coordinator, true, [:receive, tracer: collector])

    try do
      fun.()
    after
      :erlang.trace(coordinator, false, [:receive])
    end

    # Flush the trace buffer into the collector before :done. Sending
    # :done from this process without the barrier can beat in-flight
    # :receive traces and undercount Coordinator.exec.
    delivered = :erlang.trace_delivered(coordinator)

    receive do
      {:trace_delivered, ^coordinator, ^delivered} -> :ok
    after
      1_000 -> flunk(":erlang.trace_delivered/1 did not confirm within 1000ms")
    end

    send(collector, {:done, self()})

    receive do
      {:calls, counts} -> counts
    after
      1_000 -> flunk("Coordinator call tracer did not reply")
    end
  end

  defp exec_collect_loop(acc) do
    receive do
      {:trace, _pid, :receive, {:"$gen_call", _from, {:open, _, _, _, _, _, _}}} ->
        exec_collect_loop([:open | acc])

      {:trace, _pid, :receive, {:"$gen_call", _from, {:replace, _, _, _, _, _, _}}} ->
        exec_collect_loop([:replace | acc])

      {:trace, _pid, :receive, {:"$gen_call", _from, {:close, _, _}}} ->
        exec_collect_loop([:close | acc])

      {:trace, _pid, :receive, {:"$gen_call", _from, request}} ->
        exec_collect_loop([{:unexpected, request} | acc])

      {:trace, _pid, :receive, _other} ->
        exec_collect_loop(acc)

      {:done, from} ->
        send(from, {:calls, Enum.frequencies(acc)})
    end
  end

  defp worker_heap_at_spawn(fun) do
    parent = self()

    pid =
      spawn(fn ->
        send(parent, {:ready, self()})

        receive do
          :go -> fun.()
        end
      end)

    receive do
      {:ready, ^pid} -> :ok
    after
      1_000 -> flunk("spawned worker did not report ready")
    end

    {:total_heap_size, heap} = Process.info(pid, :total_heap_size)
    send(pid, :go)
    heap
  end
end

defmodule Crank.PurityTrace.SessionSequenceTest.LifecycleObserver do
  @moduledoc false

  @observed_mfas [
    {:trace, :session_create, 3},
    {:trace, :session_destroy, 1},
    {:trace, :process, 4},
    {:trace, :function, 4}
  ]

  def open do
    observer = :trace.session_create(:crank_sequence_observer, self(), [])

    Enum.each(@observed_mfas, fn mfa ->
      1 = :trace.function(observer, mfa, [{:_, [], [{:return_trace}]}], [:meta])
    end)

    1 = :trace.function(observer, {:trace, :delivered, 2}, true, [:call_count])
    observer
  end

  def delivered_count(observer) do
    {:call_count, n} = :trace.info(observer, {:trace, :delivered, 2}, :call_count)
    n
  end

  def close(observer), do: :trace.session_destroy(observer)

  def flush(observer) do
    ref = :trace.delivered(observer, :all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      1_000 ->
        raise "observer :trace.delivered/2 did not confirm within 1000ms"
    end

    drain([])
  end

  def count_subject(messages, coordinator, tracer) do
    %{vault: %{pid: trace_owner}} = :sys.get_state(coordinator)
    pairs = pair_calls(messages)

    creates =
      Enum.filter(pairs, fn
        %{
          caller: ^trace_owner,
          mfa: {:trace, :session_create, 3},
          args: [:crank_purity_trace, ^tracer, []]
        } ->
          true

        _ ->
          false
      end)

    session_handles = Enum.map(creates, & &1.return)

    destroys =
      Enum.filter(pairs, fn
        %{
          caller: ^trace_owner,
          mfa: {:trace, :session_destroy, 1},
          args: [session],
          return: true
        } ->
          session in session_handles

        _ ->
          false
      end)

    attaches =
      Enum.filter(pairs, fn
        %{
          caller: ^trace_owner,
          mfa: {:trace, :process, 4},
          args: [session, worker, true, flags],
          return: 1
        }
        when is_pid(worker) ->
          session in session_handles and :call in flags

        _ ->
          false
      end)

    arms =
      Enum.filter(pairs, fn
        %{
          caller: ^trace_owner,
          mfa: {:trace, :function, 4},
          args: [session, _mfa, true, []]
        } ->
          session in session_handles

        _ ->
          false
      end)

    workers =
      Enum.map(attaches, fn %{args: [_session, worker, true, _flags]} -> worker end)

    %{
      creates: length(creates),
      destroys: length(destroys),
      attaches: length(attaches),
      arms: length(arms),
      workers: workers,
      create_caller: if(creates == [], do: nil, else: trace_owner),
      destroy_caller: if(destroys == [], do: nil, else: trace_owner),
      attach_caller: if(attaches == [], do: nil, else: trace_owner)
    }
  end

  defp pair_calls(messages) do
    {_pending, pairs} =
      Enum.reduce(messages, {%{}, []}, fn
        {:trace, caller, :call, {:trace, function, args}}, {pending, pairs} ->
          {Map.put(pending, {caller, function}, args), pairs}

        {:trace, caller, :return_from, {:trace, function, _arity}, return}, {pending, pairs} ->
          case Map.pop(pending, {caller, function}) do
            {nil, pending} ->
              {pending, pairs}

            {args, pending} ->
              pair = %{
                caller: caller,
                mfa: {:trace, function, length(args)},
                args: args,
                return: return
              }

              {pending, [pair | pairs]}
          end

        _, acc ->
          acc
      end)

    Enum.reverse(pairs)
  end

  defp drain(acc) do
    receive do
      {:trace, caller, :call, payload} ->
        drain([{:trace, caller, :call, payload} | acc])

      {:trace, caller, :return_from, mfa, return} ->
        drain([{:trace, caller, :return_from, mfa, return} | acc])

      {:trace_ts, caller, :call, payload, _timestamp} ->
        drain([{:trace, caller, :call, payload} | acc])

      {:trace_ts, caller, :return_from, mfa, return, _timestamp} ->
        drain([{:trace, caller, :return_from, mfa, return} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
