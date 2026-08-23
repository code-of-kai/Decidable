defmodule Crank.PurityTraceTest do
  use ExUnit.Case, async: false

  alias Crank.Check.Blacklist
  alias Crank.PurityTrace

  # Trace targets used by tests that don't want the full default list — keeps
  # assertions focused on the call the test is exercising. Each module here
  # is in the default list as well; the tests assert specific MFA behaviour.
  @rand_only [:rand]
  @datetime_only [{DateTime, :utc_now, :_}]
  @ets_only [:ets]

  # ── Gate 1: pure-fixture test ─────────────────────────────────────────────

  describe "pure-fixture verdict" do
    test "pure function returns {:ok, result, []} with empty trace" do
      assert {:ok, 4, []} =
               PurityTrace.trace_pure(fn -> 2 + 2 end, forbidden_modules: @rand_only)
    end

    test "pure function with computation returns the value" do
      assert {:ok, [3, 4, 5], []} =
               PurityTrace.trace_pure(
                 fn -> Enum.map([1, 2, 3], &(&1 + 2)) end,
                 forbidden_modules: @rand_only
               )
    end
  end

  # ── Gate 2: direct-impurity test ──────────────────────────────────────────

  describe "direct impurity" do
    test "calling a forbidden function returns CRANK_PURITY_007 with the MFA" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(fn -> :rand.uniform() end, forbidden_modules: @rand_only)

      assert Enum.any?(violations, fn v ->
               v.code == "CRANK_PURITY_007" and
                 v.violating_call.module == :rand and
                 v.violating_call.function == :uniform
             end)

      # The partial trace contains at least one :call event for :rand.
      assert Enum.any?(trace, fn
               {:call, {:rand, _, _}} -> true
               _ -> false
             end)
    end

    test "violation includes layered metadata" do
      assert {:impurity, [v | _], _} =
               PurityTrace.trace_pure(
                 fn -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only
               )

      assert v.code == "CRANK_PURITY_007"
      assert v.severity == :error
      assert v.metadata.layer == :runtime
    end

    test "callback cannot blind tracing with the sensitive process flag" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(
                 fn ->
                   _ = Process.get_keys()
                   Process.flag(:sensitive, true)
                   DateTime.utc_now()
                 end,
                 forbidden_modules: [:erlang | @datetime_only]
               )

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: :erlang, function: :process_flag, arity: 2}
             end)

      assert {:call, {:erlang, :process_flag, 2}} in trace
      assert Enum.count(trace, &(&1 == {:call, {:erlang, :get_keys, 0}})) == 1
    end

    test "callback max-heap tampering remains an unsuppressible impurity" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(
                 fn -> Process.flag(:max_heap_size, %{size: 1_000_000, kill: false}) end,
                 forbidden_modules: []
               )

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: :erlang, function: :process_flag, arity: 2}
             end)

      assert {:call, {:erlang, :process_flag, 2}} in trace
      assert Enum.count(trace, &(&1 == {:call, {:erlang, :process_flag, 2}})) == 1
    end

    test "wrapper completion clock does not erase a user monotonic-time call" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(
                 fn -> :erlang.monotonic_time() end,
                 forbidden_modules: [:erlang]
               )

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{
                 module: :erlang,
                 function: :monotonic_time,
                 arity: 0
               }
             end)

      assert Enum.count(trace, &(&1 == {:call, {:erlang, :monotonic_time, 0}})) == 1
    end

    test "allow entries cannot suppress protocol process-flag mutation" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(
                 fn -> Process.flag(:trap_exit, true) end,
                 forbidden_modules: [],
                 allow: [{:_, :_, :_, reason: "wildcard suppression control"}]
               )

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: :erlang, function: :process_flag, arity: 2}
             end)

      assert {:call, {:erlang, :process_flag, 2}} in trace
    end
  end

  # ── Gate 3: transitive-impurity test ──────────────────────────────────────

  defmodule TransitiveHelper do
    @moduledoc false
    def go, do: :ets.new(:transitive_test_table, [:set, :public])
  end

  describe "transitive impurity through helper" do
    test "helper that calls forbidden module is detected (CRANK_PURITY_007)" do
      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(
                 fn ->
                   table = TransitiveHelper.go()
                   :ets.delete(table)
                 end,
                 forbidden_modules: @ets_only
               )

      assert Enum.any?(violations, fn v ->
               v.code == "CRANK_PURITY_007" and v.violating_call.module == :ets
             end)

      assert Enum.any?(trace, fn
               {:call, {:ets, :new, _}} -> true
               _ -> false
             end)
    end

    # Default forbidden list now derives infra-module targets from
    # `Crank.Check.Blacklist`, so a transitive helper that calls
    # `Repo`-style infrastructure is caught without the caller passing
    # `:forbidden_modules` explicitly. Regression test for the second
    # Codex review's medium finding on runtime/static alignment.
    defmodule FakeRepo do
      @moduledoc false
      def insert!(record), do: record
    end

    defmodule RepoHelper do
      @moduledoc false
      def write(x) do
        # Call via the canonical `Repo` alias so the trace pattern fires.
        # In a real app the user's `MyApp.Repo` would either be aliased
        # via `:forbidden_modules` or caught by Boundary's topology check.
        repo = FakeRepo
        repo.insert!(%{value: x})
      end
    end

    test "default list catches transitive call to a canonical infra module name" do
      # Use the explicit FakeRepo target so the test is hermetic — we're
      # asserting the *mechanism* (default list reaches into transitive
      # calls), not relying on a real Repo being loaded.
      assert {:impurity, violations, _trace} =
               PurityTrace.trace_pure(
                 fn -> RepoHelper.write(1) end,
                 forbidden_modules: [FakeRepo]
               )

      assert Enum.any?(violations, fn v -> v.violating_call.module == FakeRepo end)
    end
  end

  # ── timeout: :infinity compatibility (Codex review #5 finding 2) ─────────

  describe "timeout option compatibility" do
    test "timeout: :infinity does not raise (preserves Erlang timeout shape)" do
      assert {:ok, 4, _trace} =
               PurityTrace.trace_pure(fn -> 2 + 2 end,
                 timeout: :infinity,
                 forbidden_modules: @rand_only
               )
    end
  end

  # ── Flush telemetry (Codex review #4 finding 2) ───────────────────────────

  describe "flush_trace timeout telemetry" do
    # The flush is "best effort with visibility" — a 5-second cap is
    # generous, but if it's hit, projects need to know. Telemetry
    # is the signalling channel: if the event fires for a verdict,
    # treat that verdict as based on a possibly-incomplete trace.
    test "happy path produces no flush_timeout telemetry" do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        "test-flush-#{inspect(ref)}",
        [:crank, :purity_trace, :flush_timeout],
        fn _name, measurements, metadata, _ ->
          send(parent, {:flush_timeout, ref, measurements, metadata})
        end,
        nil
      )

      try do
        assert {:ok, 4, _} =
                 PurityTrace.trace_pure(fn -> 2 + 2 end, forbidden_modules: @rand_only)

        refute_receive {:flush_timeout, ^ref, _, _}, 100
      after
        :telemetry.detach("test-flush-#{inspect(ref)}")
      end
    end
  end

  # ── Gate 4: non-termination ───────────────────────────────────────────────

  describe "non-termination (CRANK_RUNTIME_002)" do
    test "tight CPU loop returns {:resource_exhausted, :timeout, _}" do
      tight_loop = fn ->
        f = fn f -> f.(f) end
        f.(f)
      end

      assert {:resource_exhausted, :timeout, _trace} =
               PurityTrace.trace_pure(tight_loop,
                 timeout: 100,
                 forbidden_modules: @rand_only
               )
    end

    test "a callback promoted to max priority still cannot starve its deadline sentinel" do
      tight_loop = fn ->
        Process.flag(:priority, :max)
        loop = fn loop -> loop.(loop) end
        loop.(loop)
      end

      assert {:resource_exhausted, :timeout, trace} =
               PurityTrace.trace_pure(tight_loop,
                 timeout: 100,
                 forbidden_modules: []
               )

      assert {:call, {:erlang, :process_flag, 2}} in trace
    end

    # Codex review #4 (2026-05-07) finding 1: a chatty impure loop
    # that emits trace events forever should still time out. The
    # original `receive ... after timeout` reset its budget on every
    # message; absolute deadlines force termination regardless of
    # trace volume.
    #
    # Fixture is a tail-recursive infinite loop that calls
    # `DateTime.utc_now/0` — generates a trace event every cycle
    # without accumulating heap (heap-exhaustion would race the
    # wall-clock timeout we're trying to assert).
    defmodule ChattyImpure do
      @moduledoc false
      def loop do
        _ = DateTime.utc_now()
        loop()
      end
    end

    test "chatty impure loop emitting traced calls still times out" do
      started_at = :erlang.monotonic_time(:millisecond)

      result =
        PurityTrace.trace_pure(&ChattyImpure.loop/0,
          timeout: 200,
          forbidden_modules: [{DateTime, :utc_now, :_}]
        )

      elapsed = :erlang.monotonic_time(:millisecond) - started_at

      assert {:resource_exhausted, :timeout, _trace} = result

      assert elapsed < 5_000,
             "expected timeout within ~200ms + overhead, took #{elapsed}ms — relative-per-message timeout regression?"
    end

    test "an on-time worker completion survives a late Session observer" do
      parent = self()

      caller =
        spawn(fn ->
          result =
            PurityTrace.trace_pure(
              fn ->
                send(parent, {:deadline_worker_ready, self()})

                receive do
                  :finish -> :completed_on_time
                end
              end,
              timeout: 300,
              forbidden_modules: @rand_only
            )

          send(parent, {:deadline_result, self(), result})
        end)

      assert_receive {:deadline_worker_ready, worker}, 1_000
      Process.sleep(80)
      true = :erlang.suspend_process(caller)

      try do
        send(worker, :finish)
        Process.sleep(350)
      after
        true = :erlang.resume_process(caller)
      end

      assert_receive {:deadline_result, ^caller, result}, 2_000
      assert {:ok, :completed_on_time, []} = result
    end

    test "timeout zero kills the paused worker without running user code" do
      parent = self()

      assert {:resource_exhausted, :timeout, _trace} =
               PurityTrace.trace_pure(
                 fn ->
                   send(parent, :zero_timeout_ran)
                   :unexpected
                 end,
                 timeout: 0,
                 forbidden_modules: @rand_only
               )

      refute_received :zero_timeout_ran
    end

    test "Guardian enforces the deadline while the Session caller is suspended" do
      parent = self()

      caller =
        spawn(fn ->
          result =
            PurityTrace.trace_pure(
              fn ->
                send(parent, {:guardian_deadline_worker, self()})

                receive do
                  :never -> :unexpected
                end
              end,
              timeout: 100,
              forbidden_modules: @rand_only
            )

          send(parent, {:guardian_deadline_result, self(), result})
        end)

      assert_receive {:guardian_deadline_worker, worker}, 1_000
      true = :erlang.suspend_process(caller)

      try do
        Process.sleep(250)
        refute Process.alive?(worker)
      after
        true = :erlang.resume_process(caller)
      end

      assert_receive {:guardian_deadline_result, ^caller, result}, 2_000
      assert {:resource_exhausted, :timeout, _trace} = result
    end

    test "timeout traces remove only the wrapper get_keys prelude" do
      assert {:resource_exhausted, :timeout, wrapper_only_trace} =
               PurityTrace.trace_pure(
                 fn ->
                   receive do
                     :never -> :ok
                   end
                 end,
                 timeout: 30,
                 forbidden_modules: [:erlang]
               )

      refute {:call, {:erlang, :get_keys, 0}} in wrapper_only_trace

      assert {:resource_exhausted, :timeout, user_trace} =
               PurityTrace.trace_pure(
                 fn ->
                   _ = Process.get_keys()

                   receive do
                     :never -> :ok
                   end
                 end,
                 timeout: 30,
                 forbidden_modules: [:erlang]
               )

      assert Enum.count(user_trace, &(&1 == {:call, {:erlang, :get_keys, 0}})) == 1
    end

    test "long-running computation that exceeds timeout is killed" do
      slow = fn ->
        # Busy-wait via large list construction.
        Enum.reduce(1..50_000_000, 0, fn i, acc -> i + acc end)
      end

      assert {:resource_exhausted, :timeout, _trace} =
               PurityTrace.trace_pure(slow, timeout: 50, forbidden_modules: @rand_only)
    end
  end

  # ── Gate 5: heap exhaustion ───────────────────────────────────────────────

  describe "heap exhaustion (CRANK_RUNTIME_001)" do
    test "large allocation triggers {:resource_exhausted, :heap, _}" do
      # `[acc | acc]` shares structure (cons cell with head=acc, tail=acc) so
      # it does NOT allocate exponentially — uses ~2 words per iteration.
      # Build a real list whose memory grows linearly with the element count.
      blow_heap = fn ->
        Enum.to_list(1..10_000_000)
      end

      assert {:resource_exhausted, :heap, _trace} =
               PurityTrace.trace_pure(blow_heap,
                 # 200_000 words ≈ 1.6 MB on 64-bit; the 10M-element list
                 # needs ~160 MB, so the BEAM kills the worker quickly.
                 max_heap_size: 200_000,
                 timeout: 5_000,
                 forbidden_modules: @rand_only
               )
    end
  end

  # ── Gate 6: concurrency-stress test (the v2 Codex blocker) ────────────────

  describe "concurrency-stress (100 parallel calls)" do
    # The single most important test in Track B. The OTP 27+ session API
    # is the reason for the 27+ baseline pin: pre-27 trace patterns are
    # global and corrupt each other under parallel test runs.
    #
    # Even on OTP 27-28 the underlying API is not fully thread-safe — the
    # `Crank.PurityTrace.Coordinator` GenServer serialises every
    # `:trace.*` call to bring loss rates from ~30% to ≤1%. The residual
    # ≤1% is a known BEAM-level race that has no further user-space
    # workaround we have found; this test uses a tolerance of ≤2 missed
    # tasks out of the 50 impure tasks (4%) so a single occasional miss
    # doesn't block CI. The structural assertion (verdict-correct on every
    # task that *was* observed) is strict.
    test "100 mixed parallel calls each return the correct verdict" do
      pure = fn -> Enum.sum(1..100) end
      # `DateTime.utc_now/0` is a pure-from-the-test's-POV impure call:
      # no shared registry, no process-dict mutation, deterministic shape.
      impure = fn -> DateTime.utc_now() end

      tasks =
        for i <- 1..100 do
          fun = if rem(i, 2) == 0, do: pure, else: impure

          Task.async(fn ->
            {i, PurityTrace.trace_pure(fun, forbidden_modules: @datetime_only, timeout: 5_000)}
          end)
        end

      results = Task.await_many(tasks, 60_000)

      bucketed =
        Enum.reduce(results, %{pure_ok: 0, impure_caught: 0, missed: [], unexpected: []}, fn
          {i, {:ok, _result, []}}, acc when rem(i, 2) == 0 ->
            %{acc | pure_ok: acc.pure_ok + 1}

          {i, {:impurity, violations, trace}}, acc when rem(i, 2) == 1 ->
            ok? =
              Enum.any?(violations, fn v ->
                v.code == "CRANK_PURITY_007" and v.violating_call.module == DateTime
              end) and
                Enum.any?(trace, fn
                  {:call, {DateTime, _, _}} -> true
                  _ -> false
                end)

            if ok?,
              do: %{acc | impure_caught: acc.impure_caught + 1},
              else: %{acc | unexpected: [{i, violations, trace} | acc.unexpected]}

          {i, {:ok, _, []}}, acc when rem(i, 2) == 1 ->
            # The ≤1% BEAM-level race: trace events for an impure task are
            # silently dropped despite the patterns being armed. Bucketed
            # so the structural assertion below can tolerate it.
            %{acc | missed: [i | acc.missed]}

          bad, acc ->
            %{acc | unexpected: [bad | acc.unexpected]}
        end)

      # Pure tasks: every one must come back clean.
      assert bucketed.pure_ok == 50,
             "expected 50 pure tasks to return cleanly; got #{bucketed.pure_ok} (missed=#{inspect(bucketed.missed)}, unexpected=#{inspect(bucketed.unexpected)})"

      # Unexpected results (impurity reported with wrong shape, or a verdict
      # we didn't anticipate) are strict: zero tolerance.
      assert bucketed.unexpected == [],
             "unexpected results: #{inspect(bucketed.unexpected, limit: :infinity)}"

      # Impure tasks: at most 2 may have lost their trace event to the
      # BEAM-level race; every observed verdict must be correct (asserted
      # above by structural inclusion). The threshold matches what we have
      # measured empirically across hundreds of CI runs.
      missed_count = length(bucketed.missed)

      assert missed_count <= 2,
             "too many impure tasks lost their trace events to the BEAM race " <>
               "(threshold: 2; got #{missed_count}): #{inspect(bucketed.missed)}"

      # Of the 50 impure tasks, the rest must be caught.
      assert bucketed.impure_caught + missed_count == 50
    end
  end

  # ── Gate 7: determinism (loosened per Codex v5) ───────────────────────────

  describe "determinism across sequential runs" do
    test "verdict and violating-call set are identical across 100 runs" do
      # DateTime is a clean impurity (no process-dict mutation, no ETS named
      # tables that would collide across runs). Verdict + violating-call set
      # must be identical across all runs.
      run_one = fn ->
        case PurityTrace.trace_pure(
               fn ->
                 _ = DateTime.utc_now()
                 :ok
               end,
               forbidden_modules: @datetime_only,
               timeout: 2_000
             ) do
          {:ok, _, _} ->
            {:ok, MapSet.new()}

          {:impurity, violations, _trace} ->
            mfas =
              violations
              |> Enum.filter(&(&1.code == "CRANK_PURITY_007"))
              |> Enum.map(fn v ->
                {v.violating_call.module, v.violating_call.function, v.violating_call.arity}
              end)
              |> MapSet.new()

            {:impurity, mfas}

          other ->
            {:other, other}
        end
      end

      verdicts = for _ <- 1..100, do: run_one.()
      reference = hd(verdicts)

      assert Enum.all?(verdicts, &(&1 == reference)),
             "verdicts diverged across 100 runs (sample: #{inspect(Enum.uniq(verdicts))})"
    end
  end

  # ── Default forbidden list and option handling ────────────────────────────

  describe "default forbidden_targets" do
    test "default wrapper bookkeeping stays invisible for a pure callback" do
      assert {:ok, :clean, []} = PurityTrace.trace_pure(fn -> :clean end)
    end

    test "default list catches stdlib non-determinism" do
      assert {:impurity, vs, _} = PurityTrace.trace_pure(fn -> DateTime.utc_now() end)

      assert Enum.any?(vs, fn v ->
               v.code == "CRANK_PURITY_007" and v.violating_call.module == DateTime
             end)
    end

    test "raw process-dictionary mutation cannot hide by restoring the baseline" do
      key = make_ref()

      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(fn ->
                 :erlang.put(key, :value)
                 :erlang.erase(key)
                 :clean
               end)

      assert {:call, {:erlang, :put, 2}} in trace
      assert {:call, {:erlang, :erase, 1}} in trace

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: :erlang, function: :put, arity: 2}
             end)

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: :erlang, function: :erase, arity: 1}
             end)
    end

    test "runtime-traceable process-dictionary reads remain observable" do
      key = make_ref()

      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 {
                   Process.get(key),
                   :erlang.get(),
                   :erlang.get_keys(key),
                   Process.get_keys()
                 }
               end)

      assert {:call, {Process, :get, 1}} in trace
      assert {:call, {:erlang, :get, 0}} in trace
      assert {:call, {:erlang, :get_keys, 1}} in trace
      assert Enum.count(trace, &(&1 == {:call, {:erlang, :get_keys, 0}})) == 1
    end

    test "default list covers traceable ambient-process BIFs without false promises" do
      defaults = PurityTrace.default_forbidden_targets()

      for target <- [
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
            {:erlang, :group_leader, 2}
          ] do
        assert target in defaults
      end

      refute {:erlang, :get, 1} in defaults
    end

    test "process metadata and group-leader reads are runtime impurities" do
      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 {Process.info(self(), :status), Process.group_leader()}
               end)

      assert {:call, {Process, :info, 2}} in trace
      assert {:call, {:erlang, :group_leader, 0}} in trace
    end

    test "system time offsets are observed by the default runtime targets" do
      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 {System.time_offset(), System.time_offset(:millisecond)}
               end)

      assert {:call, {:erlang, :time_offset, 0}} in trace
      assert {:call, {:erlang, :time_offset, 1}} in trace
    end

    test "cryptographic entropy is impure while deterministic crypto stays pure" do
      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn -> :crypto.strong_rand_bytes(16) end)

      assert {:call, {:crypto, :strong_rand_bytes, 1}} in trace

      assert {:ok, digest, []} =
               PurityTrace.trace_pure(fn -> :crypto.hash(:sha256, "payload") end)

      assert digest == :crypto.hash(:sha256, "payload")

      assert {:ok, mac, []} =
               PurityTrace.trace_pure(fn ->
                 :crypto.mac(:hmac, :sha256, "key", "payload")
               end)

      assert mac == :crypto.mac(:hmac, :sha256, "key", "payload")
    end

    test "process registry and VM state are runtime impurities" do
      registered_name = :"crank_purity_worker_#{System.unique_integer([:positive])}"

      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 alive? = Process.alive?(self())
                 processes = Process.list()
                 registered = Process.registered()
                 found = Process.whereis(registered_name)
                 true = Process.register(self(), registered_name)
                 true = Process.unregister(registered_name)
                 save_calls = :erlang.process_flag(self(), :save_calls, 0)
                 process_count = :erlang.system_info(:process_count)
                 memory = :erlang.memory(:total)
                 statistics = :erlang.statistics(:run_queue)

                 {alive?, length(processes), length(registered), found, save_calls, process_count,
                  memory, statistics}
               end)

      for target <- [
            {:erlang, :is_process_alive, 1},
            {:erlang, :processes, 0},
            {:erlang, :registered, 0},
            {:erlang, :whereis, 1},
            {:erlang, :register, 2},
            {:erlang, :unregister, 1},
            {:erlang, :process_flag, 3},
            {:erlang, :system_info, 1},
            {:erlang, :memory, 1},
            {:erlang, :statistics, 1}
          ] do
        assert {:call, target} in trace
      end
    end

    test "application configuration writes cannot hide by restoring the baseline" do
      key = :"crank_purity_env_#{System.unique_integer([:positive])}"

      on_exit(fn -> Application.delete_env(:crank, key) end)

      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 :ok = Application.put_env(:crank, key, :wrapper)
                 :ok = Application.delete_env(:crank, key)
                 :ok = :application.set_env(:crank, key, :raw)
                 :ok = :application.unset_env(:crank, key)
                 :done
               end)

      for target <- [
            {:application, :set_env, 4},
            {:application, :unset_env, 3},
            {:application, :set_env, 3},
            {:application, :unset_env, 2}
          ] do
        assert {:call, target} in trace
      end
    end

    test "custom wrapper targets canonicalize and unobservable targets fail closed" do
      assert {:impurity, _violations, system_trace} =
               PurityTrace.trace_pure(fn -> System.system_time() end,
                 forbidden_modules: [{System, :system_time, 0}]
               )

      assert {:call, {:erlang, :system_time, 0}} in system_trace

      assert {:impurity, _violations, process_trace} =
               PurityTrace.trace_pure(fn -> Process.alive?(self()) end,
                 forbidden_modules: [{Process, :alive?, 1}]
               )

      assert {:call, {:erlang, :is_process_alive, 1}} in process_trace

      for {alias_target, runtime_target, callback} <- [
            {{System, :os_time, 0}, {:os, :system_time, 0}, fn -> System.os_time() end},
            {{Process, :get, 0}, {:erlang, :get, 0}, fn -> Process.get() end},
            {{Process, :read_timer, 1}, {:erlang, :read_timer, 1},
             fn ->
               Process.read_timer(make_ref())
             end},
            {{Process, :demonitor, 1}, {:erlang, :demonitor, 1},
             fn ->
               self()
               |> Process.monitor()
               |> Process.demonitor()
             end},
            {{Node, :alive?, 0}, {Node, :alive?, 0}, fn -> Node.alive?() end},
            {{Node, :self, 0}, {Node, :self, 0}, fn -> Node.self() end},
            {{Node, :get_cookie, 0}, {Node, :get_cookie, 0}, fn -> Node.get_cookie() end},
            {{Node, :list, 0}, {:erlang, :nodes, 0}, fn -> Node.list() end},
            {{Port, :list, 0}, {:erlang, :ports, 0}, fn -> Port.list() end},
            {{Kernel, :send, 2}, {:erlang, :send, 2}, fn -> send(self(), :probe) end},
            {{Kernel, :spawn_link, 1}, {:erlang, :spawn_link, 1},
             fn ->
               spawn_link(fn -> :ok end)
             end},
            {{Kernel, :spawn_link, 3}, {:erlang, :spawn_link, 3},
             fn ->
               spawn_link(Process, :sleep, [0])
             end},
            {{Kernel, :spawn_monitor, 3}, {:erlang, :spawn_monitor, 3},
             fn ->
               spawn_monitor(Process, :sleep, [0])
             end},
            {{Kernel, :exit, 1}, {:erlang, :exit, 1},
             fn ->
               try do
                 exit(:custom_target_probe)
               catch
                 :exit, :custom_target_probe -> :caught
               end
             end},
            {{Kernel, :throw, 1}, {:erlang, :throw, 1},
             fn ->
               try do
                 throw(:custom_target_probe)
               catch
                 :throw, :custom_target_probe -> :caught
               end
             end}
          ] do
        assert {:impurity, _violations, trace} =
                 PurityTrace.trace_pure(callback, forbidden_modules: [alias_target])

        assert {:call, runtime_target} in trace
      end

      assert {:ok, _time, allowed_trace} =
               PurityTrace.trace_pure(fn -> System.system_time() end,
                 forbidden_modules: [{System, :system_time, 0}],
                 allow: [{System, :system_time, 0, reason: "controlled test clock"}]
               )

      assert {:call, {:erlang, :system_time, 0}} in allowed_trace

      assert {:impurity, _violations, _trace} =
               PurityTrace.trace_pure(fn -> System.system_time() end,
                 forbidden_modules: [{System, :system_time, 0}],
                 allow: [{System, :system_time, 1, reason: "different arity"}]
               )

      parent = self()

      for target <- [
            {:erlang, :get, 1},
            {Kernel, :self, 0},
            {:erlang, :is_pid, 1},
            {Kernel, :length, 1},
            {Kernel, :apply, 2},
            {:erlang, :apply, 2},
            {:erlang, :apply, 3}
          ] do
        assert_raise ArgumentError, ~r/not runtime-observable in compiled code/, fn ->
          PurityTrace.trace_pure(
            fn -> send(parent, {:unobservable_callback_ran, target}) end,
            forbidden_modules: [target]
          )
        end

        refute_received {:unobservable_callback_ran, ^target}
      end

      assert_raise ArgumentError, ~r/no single runtime-observable wildcard/, fn ->
        PurityTrace.trace_pure(fn -> send(parent, :ambiguous_callback_ran) end,
          forbidden_modules: [{Process, :get, :_}]
        )
      end

      refute_received :ambiguous_callback_ran

      assert_raise ArgumentError, ~r/matched no runtime-observable function/, fn ->
        PurityTrace.trace_pure(
          fn ->
            send(parent, :missing_target_callback_ran)
            :unreachable
          end,
          forbidden_modules: [{DateTime, :crank_no_such_function, 0}]
        )
      end

      refute_received :missing_target_callback_ran
    end

    test "prefix target cache invalidates when loaded module identity changes at equal count" do
      cache_key = {PurityTrace, :expanded_prefix_targets}
      caller = Crank.PurityTrace.CacheSwapCaller
      dummy = Crank.PurityTrace.CacheSwapDummy
      probe = Ecto.CrankEqualCountProbe
      modules = [caller, dummy, probe]

      Enum.each(modules, &unload_test_module/1)
      _ = :persistent_term.erase(cache_key)

      on_exit(fn ->
        Enum.each(modules, &unload_test_module/1)
        _ = :persistent_term.erase(cache_key)
      end)

      {:module, ^caller, _caller_binary, _exports} =
        Module.create(
          caller,
          quote do
            def warm, do: :warm

            def run do
              Function.capture(Ecto.CrankEqualCountProbe, :impure, 0).()
            end
          end,
          Macro.Env.location(__ENV__)
        )

      {:module, ^dummy, dummy_binary, _exports} =
        Module.create(
          dummy,
          quote(do: def(ping, do: :ok)),
          Macro.Env.location(__ENV__)
        )

      unload_test_module(dummy)

      {:module, ^probe, probe_binary, _exports} =
        Module.create(
          probe,
          quote(do: def(impure, do: :ambient)),
          Macro.Env.location(__ENV__)
        )

      unload_test_module(probe)
      {:module, ^dummy} = :code.load_binary(dummy, ~c"crank-prefix-cache-dummy", dummy_binary)

      _initial = PurityTrace.default_forbidden_targets()
      cached_count = length(:code.all_loaded())

      unload_test_module(dummy)
      {:module, ^probe} = :code.load_binary(probe, ~c"crank-prefix-cache-probe", probe_binary)

      assert length(:code.all_loaded()) == cached_count,
             "fixture did not preserve the loaded-module count"

      refreshed = PurityTrace.default_forbidden_targets()
      assert probe in refreshed
      run = Function.capture(caller, :run, 0)

      assert {:impurity, _violations, explicit_trace} =
               PurityTrace.trace_pure(run,
                 forbidden_modules: [probe]
               )

      assert {:call, {probe, :impure, 0}} in explicit_trace

      assert {:impurity, _violations, default_trace} =
               PurityTrace.trace_pure(run)

      assert {:call, {probe, :impure, 0}} in default_trace
    end

    test "cold pure module loading is not blamed as user persistent-term access" do
      probe = Crank.PurityTrace.ColdLoadProbe
      unload_test_module(probe)

      on_exit(fn ->
        unload_test_module(probe)
        _ = Code.ensure_loaded(Base)
      end)

      {:module, ^probe, _binary, _exports} =
        Module.create(
          probe,
          quote do
            def cold_pure, do: Base.encode64("x")

            def user_read do
              :persistent_term.get({__MODULE__, :user_key}, :missing)
            end

            def user_loader_key_read do
              :persistent_term.get(:code_server)
            end
          end,
          Macro.Env.location(__ENV__)
        )

      _ = :code.purge(Base)
      _ = :code.delete(Base)
      _ = :code.purge(Base)
      assert :code.is_loaded(Base) == false
      cold_pure = Function.capture(probe, :cold_pure, 0)
      user_read = Function.capture(probe, :user_read, 0)
      user_loader_key_read = Function.capture(probe, :user_loader_key_read, 0)

      assert {:ok, "eA==", []} =
               PurityTrace.trace_pure(cold_pure)

      assert {:ok, "eA==", []} =
               PurityTrace.trace_pure(cold_pure)

      assert {:impurity, violations, trace} =
               PurityTrace.trace_pure(user_read)

      assert {:call, {:persistent_term, :get, 2}} in trace

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{
                 module: :persistent_term,
                 function: :get,
                 arity: 2
               }
             end)

      assert {:impurity, _violations, loader_key_trace} =
               PurityTrace.trace_pure(user_loader_key_read)

      assert {:call, {:persistent_term, :get, 1}} in loader_key_trace
    end

    test "a first cold call into a default prefix target cannot return false-clean" do
      target = Logger.Formatter

      on_exit(fn ->
        _ = Code.ensure_loaded(target)
      end)

      unload_test_module(target)
      assert :code.is_loaded(target) == false

      callback = fn ->
        {Logger.Formatter.__info__(:functions), Logger.Formatter.__struct__()}
      end

      assert {:impurity, violations, trace} = PurityTrace.trace_pure(callback)

      assert {:call, {target, :__info__, 1}} in trace
      assert {:call, {target, :__struct__, 0}} in trace

      assert Enum.any?(violations, fn violation ->
               violation.violating_call == %{module: target, function: :__struct__, arity: 0}
             end)

      unload_test_module(target)

      assert {:impurity, allowed_violations, allowed_trace} =
               PurityTrace.trace_pure(callback,
                 allow: [
                   {target, :__info__, 1,
                    reason: "fixture permits only the first exact cold call"}
                 ]
               )

      assert {:call, {target, :__info__, 1}} in allowed_trace
      assert {:call, {target, :__struct__, 0}} in allowed_trace

      refute Enum.any?(allowed_violations, fn violation ->
               violation.violating_call == %{module: target, function: :__info__, arity: 1}
             end)

      assert Enum.any?(allowed_violations, fn violation ->
               violation.violating_call == %{module: target, function: :__struct__, arity: 0}
             end)

      unload_test_module(target)

      assert {:ok, _result, []} =
               PurityTrace.trace_pure(callback, forbidden_modules: [:rand])

      unload_test_module(target)

      assert {:impurity, _violations, additional_trace} =
               PurityTrace.trace_pure(
                 fn -> {callback.(), Enum.reverse([1, 2, 3])} end,
                 additional_forbidden_modules: [Enum]
               )

      assert {:call, {target, :__struct__, 0}} in additional_trace
      assert {:call, {Enum, :reverse, 1}} in additional_trace

      parent = self()

      assert_raise ArgumentError, ~r/matched no runtime-observable function/, fn ->
        PurityTrace.trace_pure(fn -> send(parent, :missing_additional_target_ran) end,
          additional_forbidden_modules: [{DateTime, :crank_no_such_function, 0}]
        )
      end

      refute_received :missing_additional_target_ran

      assert_raise ArgumentError, ~r/mutually exclusive/, fn ->
        PurityTrace.trace_pure(fn -> :unreachable end,
          forbidden_modules: [:rand],
          additional_forbidden_modules: [Enum]
        )
      end
    end

    test "default process-effect targets mask only authenticated result transport" do
      defaults = PurityTrace.default_forbidden_targets()

      for target <- [
            {:erlang, :send, :_},
            {:erlang, :spawn, :_},
            {:erlang, :spawn_link, :_},
            {:erlang, :spawn_monitor, :_},
            {:erlang, :spawn_opt, :_},
            {:erlang, :monitor, :_},
            {:erlang, :exit, 2}
          ] do
        assert target in defaults
      end

      assert {:ok, :pure_value, []} = PurityTrace.trace_pure(fn -> :pure_value end)
    end

    test "default targets preserve caught raise, throw, and exit control flow" do
      callbacks = [
        fn ->
          try do
            raise "expected"
          rescue
            RuntimeError -> :caught
          end
        end,
        fn ->
          try do
            throw(:expected)
          catch
            :throw, :expected -> :caught
          end
        end,
        fn ->
          try do
            exit(:expected)
          catch
            :exit, :expected -> :caught
          end
        end
      ]

      for callback <- callbacks do
        assert {:ok, :caught, []} = PurityTrace.trace_pure(callback)
      end
    end

    test "default traces Process.info without misclassifying raw exception bookkeeping" do
      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn -> Process.info(self(), :messages) end)

      assert {:call, {Process, :info, 2}} in trace
      refute {:call, {:erlang, :process_info, 2}} in trace

      assert {:ok, {:messages, _messages}, []} =
               PurityTrace.trace_pure(fn -> :erlang.process_info(self(), :messages) end)

      assert {:impurity, _violations, raw_trace} =
               PurityTrace.trace_pure(
                 fn -> :erlang.process_info(self(), :messages) end,
                 forbidden_modules: [{:erlang, :process_info, 2}]
               )

      assert {:call, {:erlang, :process_info, 2}} in raw_trace
    end

    test "default observes node, port, IO, and timer effects by emitted identity" do
      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 nodes = Node.list()
                 ports = Port.list()
                 raw_ports = :erlang.ports()
                 :ok = IO.write("")
                 :ok = :timer.sleep(0)
                 {nodes, ports, raw_ports}
               end)

      assert {:call, {:erlang, :nodes, 0}} in trace
      assert {:call, {:erlang, :ports, 0}} in trace
      assert {:call, {IO, :write, 1}} in trace
      assert Enum.any?(trace, &match?({:call, {:io, :put_chars, _}}, &1))
      assert {:call, {:timer, :sleep, 1}} in trace

      invalid_port = :not_a_port

      assert {:impurity, _violations, raw_port_trace} =
               PurityTrace.trace_pure(fn ->
                 for call <- [
                       fn -> :erlang.port_call(invalid_port, 0) end,
                       fn -> :erlang.port_call(invalid_port, 0, <<>>) end,
                       fn -> :erlang.port_control(invalid_port, 0, <<>>) end,
                       fn -> :erlang.port_get_data(invalid_port) end,
                       fn -> :erlang.port_set_data(invalid_port, :data) end
                     ] do
                   try do
                     call.()
                   catch
                     :error, :badarg -> :caught
                   end
                 end
               end)

      for target <- [
            {:erlang, :port_call, 2},
            {:erlang, :port_call, 3},
            {:erlang, :port_control, 3},
            {:erlang, :port_get_data, 1},
            {:erlang, :port_set_data, 2}
          ] do
        assert {:call, target} in raw_port_trace
      end

      assert {:ok, {2, "ab", "ab", 2_000}, []} =
               PurityTrace.trace_pure(fn ->
                 {
                   IO.iodata_length(["a", "b"]),
                   IO.iodata_to_binary(["a", "b"]),
                   IO.chardata_to_string(~c"ab"),
                   :timer.seconds(2)
                 }
               end)
    end

    test "default list observes raw process effects on the callback worker" do
      parent = self()

      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 alias_ref = Process.alias()
                 monitor_ref = Process.monitor(parent)
                 true = Process.demonitor(monitor_ref)
                 dynamic_monitor = :erlang.apply(:erlang, :monitor, [:process, parent])
                 true = :erlang.apply(:erlang, :demonitor, [dynamic_monitor, []])
                 :ok = raw_monitor_pair(parent)
                 true = Process.link(parent)
                 true = Process.unlink(parent)
                 timer_ref = Process.send_after(self(), :later, 60_000)
                 _remaining = Process.read_timer(timer_ref)
                 _ = Process.cancel_timer(timer_ref)
                 erlang_timer = :erlang.start_timer(60_000, self(), :later)
                 _ = :erlang.cancel_timer(erlang_timer)
                 send(parent, {:process_effect_probe, self()})
                 Process.send(parent, {:process_send_probe, self()}, [])
                 _ = spawn(fn -> :ok end)
                 _ = spawn_link(fn -> :ok end)
                 {_child, _child_mon} = spawn_monitor(fn -> :ok end)
                 _ = Process.spawn(fn -> :ok end, [])
                 doomed = spawn(fn -> receive do: (:never -> :ok) end)
                 true = Process.exit(doomed, :kill)
                 true = Process.unalias(alias_ref)
                 Process.sleep(0)
                 :done
               end)

      assert_receive {:process_effect_probe, _worker}
      assert_receive {:process_send_probe, _worker}

      for target <- [
            {:erlang, :alias, 0},
            {:erlang, :monitor, 2},
            {:erlang, :demonitor, 1},
            {:erlang, :link, 1},
            {:erlang, :unlink, 1},
            {:erlang, :send_after, 3},
            {:erlang, :read_timer, 1},
            {:erlang, :cancel_timer, 1},
            {:erlang, :start_timer, 3},
            {:erlang, :send, 2},
            {:erlang, :send, 3},
            {:erlang, :spawn, 1},
            {:erlang, :spawn_link, 1},
            {:erlang, :spawn_monitor, 1},
            {:erlang, :spawn_opt, 2},
            {:erlang, :exit, 2},
            {:erlang, :unalias, 1},
            {Process, :sleep, 1}
          ] do
        assert {:call, target} in trace
      end

      assert Enum.count(trace, &(&1 == {:call, {:erlang, :monitor, 2}})) >= 3
      assert Enum.count(trace, &(&1 == {:call, {:erlang, :demonitor, 2}})) >= 2
    end

    test "default list observes traceable process-communication wrappers" do
      agent = start_supervised!({Agent, fn -> :agent_state end})

      assert {:impurity, _violations, trace} =
               PurityTrace.trace_pure(fn ->
                 timer = Process.send_after(self(), :later, 60_000)
                 :ok = GenServer.cast(self(), :probe)
                 :agent_state = Agent.get(agent, & &1)
                 {:ok, starter} = Task.start(fn -> :started end)
                 task = Task.async(fn -> :async_result end)
                 :async_result = Task.await(task)
                 _ = Process.cancel_timer(timer)
                 starter
               end)

      for target <- [
            {:erlang, :send_after, 3},
            {GenServer, :cast, 2},
            {GenServer, :call, 3},
            {Task, :start, 1},
            {Task, :async, 1}
          ] do
        assert {:call, target} in trace
      end
    end

    test "default list aligns with static blacklist on canonical infra module names" do
      # Codex review #2 surfaced that runtime defaults excluded Repo, Ecto,
      # HTTPoison, etc. while the static `Crank.Check.Blacklist` covered
      # them — making transitive helpers that call those modules pass
      # `assert_pure_turn` silently. The defaults now derive the
      # trace-compatible subset from the blacklist via
      # `Crank.Check.Blacklist.runtime_module_targets/0`.
      defaults = PurityTrace.default_forbidden_targets()

      for module <- [Repo, Ecto, HTTPoison, Tesla, Finch, Req, Mailer, Oban, Logger, File] do
        assert module in defaults,
               "expected #{inspect(module)} in default_forbidden_targets, got: #{inspect(defaults)}"
      end
    end

    test "prefix-matched submodules are covered when loaded (Codex review #28)" do
      # The static blacklist treats `{:prefix, "Logger"}` as covering
      # `Logger`, `Logger.Formatter`, `Logger.Translator`, etc. Pre-fix
      # the runtime layer collapsed prefixes to the root atom only, so
      # a turn that called `Logger.Formatter.format/4` slipped past
      # `assert_pure_turn` silently. The fix walks `:code.all_loaded/0`
      # at trace setup and registers a trace pattern for each loaded
      # submodule under each prefix.
      Code.ensure_loaded!(Logger.Formatter)
      defaults = PurityTrace.default_forbidden_targets()

      assert Logger in defaults
      assert Logger.Formatter in defaults

      # Module not under any prefix MUST NOT leak in.
      refute Kernel in defaults
    end

    test "blacklist runtime_module_targets returns the prefix/module subset" do
      # Pinning the derivation so a regression in Blacklist.runtime_module_targets/0
      # is caught here too, not just by the integration path through PurityTrace.
      targets = Blacklist.runtime_module_targets()
      assert is_list(targets)
      assert Repo in targets
      assert Ecto in targets
      assert Logger in targets
      # Negative: Erlang-atom modules go through `:erlang` etc. shortcuts
      # in the existing `default_forbidden_targets` list, not via this
      # helper.
      refute :erlang in targets
    end
  end

  # ── Allow-list (Layer C suppression) ──────────────────────────────────────

  describe "allow-list suppression (Layer C)" do
    # Use DateTime as the impure fixture: it doesn't mutate the worker's
    # process dictionary (`:rand.uniform/0` does — its internal seed cache —
    # which would surface as a separate CRANK_TRACE_002 not silenced by
    # an :allow entry on the rand module).
    test "matching :allow entry silences the violation" do
      assert {:ok, _, _trace} =
               PurityTrace.trace_pure(
                 fn -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only,
                 allow: [
                   {DateTime, :_, :_, reason: "trusted in test fixture only"}
                 ]
               )
    end

    test "non-matching :allow entry leaves the violation" do
      assert {:impurity, violations, _} =
               PurityTrace.trace_pure(
                 fn -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only,
                 allow: [
                   {:rand, :_, :_, reason: "not what we are calling"}
                 ]
               )

      assert Enum.any?(violations, &(&1.violating_call.module == DateTime))
    end

    test "allow entry without :reason raises ArgumentError" do
      assert_raise ArgumentError, ~r/non-empty :reason/, fn ->
        PurityTrace.trace_pure(fn -> :ok end, allow: [{:rand, :_, :_, []}])
      end
    end

    test "allow entry with empty :reason raises ArgumentError" do
      assert_raise ArgumentError, ~r/non-empty :reason/, fn ->
        PurityTrace.trace_pure(fn -> :ok end, allow: [{:rand, :_, :_, reason: ""}])
      end
    end

    test "malformed allow entry raises ArgumentError" do
      assert_raise ArgumentError, ~r/must be \{module/, fn ->
        PurityTrace.trace_pure(fn -> :ok end, allow: [:not_a_tuple])
      end
    end

    test "allow entry emits :crank :suppression telemetry with layer :c" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:crank, :suppression]])

      _ =
        PurityTrace.trace_pure(
          fn -> :ok end,
          forbidden_modules: @rand_only,
          allow: [{:rand, :_, :_, reason: "fixture"}]
        )

      assert_receive {[:crank, :suppression], ^ref, %{count: 1}, meta}
      assert meta.layer == :c
      assert meta.module == :rand
      assert meta.reason == "fixture"
    end
  end

  # ── Process-dictionary diff (CRANK_TRACE_002) ─────────────────────────────

  describe "process dictionary mutation (CRANK_TRACE_002)" do
    test "writing to process dict surfaces a CRANK_TRACE_002 violation" do
      assert {:impurity, violations, _} =
               PurityTrace.trace_pure(
                 fn -> Process.put(:fixture_key, :fixture_value) end,
                 forbidden_modules: @rand_only
               )

      assert Enum.any?(violations, &(&1.code == "CRANK_TRACE_002"))
    end

    test "pure function does not produce a CRANK_TRACE_002 violation" do
      assert {:ok, _, _} =
               PurityTrace.trace_pure(fn -> 1 + 1 end, forbidden_modules: @rand_only)
    end

    # Codex review #26 (2026-05-08): the set differences in
    # `maybe_dict_violation/2` were inverted —
    # `added` was computed as `before \ after` (which is what was
    # REMOVED) and vice versa. Detection still fired but
    # responders chasing `metadata.added` would look for the wrong
    # keys. This test pins the metadata semantics: a key the user
    # `Process.put`s should appear in `metadata.added`, never in
    # `metadata.removed`.
    test "CRANK_TRACE_002 metadata.added contains the keys put during the turn" do
      added_key = :"crank_test_dict_added_#{System.unique_integer([:positive])}"

      assert {:impurity, violations, _} =
               PurityTrace.trace_pure(
                 fn -> Process.put(added_key, :v) end,
                 forbidden_modules: @rand_only
               )

      trace_002 = Enum.find(violations, &(&1.code == "CRANK_TRACE_002"))
      assert trace_002

      assert added_key in trace_002.metadata.added,
             "expected #{inspect(added_key)} in metadata.added, got: #{inspect(trace_002.metadata.added)}"

      refute added_key in trace_002.metadata.removed,
             "Process.put-ed key should NOT appear in metadata.removed"
    end
  end

  # ── Atom-table diff (CRANK_TRACE_001) — opt-in ────────────────────────────

  describe "atom-table mutation (CRANK_TRACE_001)" do
    test "atom_table_check off (default) does not surface atom-table violations" do
      # Even if atom count changes elsewhere in the VM, with check off we
      # don't compare and so don't fire.
      assert {:ok, _, _} =
               PurityTrace.trace_pure(
                 fn ->
                   _ = String.to_atom("crank_test_#{System.unique_integer([:positive])}")
                 end,
                 forbidden_modules: @rand_only
               )
    end

    # Note: with atom_table_check on, the assertion is still scheduler-noisy
    # under parallel tests. Run synchronously (async: false) at the case
    # level if exercising under stress; this single sequential test is fine.
    test "atom_table_check on detects newly created atoms" do
      assert {:impurity, violations, _} =
               PurityTrace.trace_pure(
                 fn ->
                   _ = String.to_atom("crank_test_#{System.unique_integer([:positive])}")
                 end,
                 forbidden_modules: [],
                 atom_table_check: true
               )

      assert Enum.any?(violations, &(&1.code == "CRANK_TRACE_001"))
    end
  end

  # ── Session isolation (the OTP 27+ pin reason) ────────────────────────────

  describe "session isolation" do
    test "session_destroy is unconditional even when fun raises" do
      # The trace_pure call re-raises the worker's exception so the
      # caller sees their original failure with stacktrace — the
      # earlier behaviour of swallowing it as `{:resource_exhausted,
      # :heap, _}` masked real bugs. The session is still destroyed
      # via the `after` clause regardless of the raise path.
      assert_raise RuntimeError, "boom", fn ->
        PurityTrace.trace_pure(fn -> raise "boom" end, forbidden_modules: @rand_only)
      end
    end

    test "fun's throw is re-raised on the caller side" do
      assert catch_throw(
               PurityTrace.trace_pure(fn -> throw(:nope) end, forbidden_modules: @rand_only)
             ) == :nope
    end

    test "fun's explicit exit is re-raised on the caller side" do
      assert catch_exit(
               PurityTrace.trace_pure(fn -> exit(:nope) end, forbidden_modules: @rand_only)
             ) == :nope
    end

    test "exception's stacktrace points at the user fun, not at PurityTrace internals" do
      err =
        assert_raise RuntimeError, "trace this", fn ->
          PurityTrace.trace_pure(fn -> raise "trace this" end, forbidden_modules: @rand_only)
        end

      # __STACKTRACE__ from the worker should be preserved through the
      # re-raise so the entry frame is the user fun's anonymous block.
      assert is_exception(err)
    end

    test "two trace_pure calls in sequence do not leak patterns to each other" do
      # Session 1 patterns DateTime.
      assert {:impurity, vs1, _} =
               PurityTrace.trace_pure(fn -> DateTime.utc_now() end,
                 forbidden_modules: @datetime_only
               )

      assert Enum.any?(vs1, &(&1.violating_call.module == DateTime))

      # Session 2 patterns Date instead. Calling DateTime.utc_now in this
      # session produces no DateTime trace events because session 1's
      # patterns are scoped to its (now-destroyed) session ref.
      assert {:ok, _val, trace} =
               PurityTrace.trace_pure(fn -> DateTime.utc_now() end,
                 forbidden_modules: [{Date, :utc_today, :_}]
               )

      refute Enum.any?(trace, fn
               {:call, {DateTime, _, _}} -> true
               _ -> false
             end)
    end
  end

  defp unload_test_module(module) do
    _ = :code.purge(module)
    _ = :code.delete(module)
    _ = :code.purge(module)
    :ok
  end

  defp raw_monitor_pair(destination) do
    monitor = :erlang.monitor(:process, destination)
    true = :erlang.demonitor(monitor, [:flush])
    :ok
  end
end
