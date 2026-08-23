defmodule Crank.Server.AuthorityTraceTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @return_trace [{:_, [], [{:return_trace}]}]

  @traced [
    {Crank, :instantiate, 2},
    {Crank, :new, 2},
    {Crank, :resume, 1},
    {Crank, :turn, 2}
  ]

  defmodule Probe do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(:go, :idle, m), do: {:next, :done, m}
    def turn(:stay, :idle, m), do: {:stay, m}
  end

  setup do
    _ = Code.ensure_loaded(Crank)
    :ok
  end

  test "Mode A start: one instantiate call/return matching the stored machine" do
    with_session(fn session ->
      {pid, events} =
        traced_start(session, fn -> Crank.Server.start_link(Probe, []) end)

      on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

      {:ok, returned} =
        assert_paired(events, pid, {Crank, :instantiate, 2}, fn
          {Crank, :instantiate, [Probe, _]} -> true
          _ -> false
        end)

      assert returned == stored_machine(pid)
      refute_mfa(events, {Crank, :new, 2})
      Crank.Server.stop(pid)
    end)
  end

  test "Mode A turn: one Crank.turn/2 call/return on the server pid" do
    {:ok, pid} = Crank.Server.start_link(Probe, [])
    on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

    with_session(fn session ->
      exec(fn -> :trace.process(session, pid, true, [:call]) end)
      assert Crank.Server.turn(pid, :go) == :done
      events = flush_pids(session, [pid])

      returned =
        assert_paired(events, pid, {Crank, :turn, 2}, fn
          {Crank, :turn, [%Crank{module: Probe}, :go]} -> true
          _ -> false
        end)

      assert returned == stored_machine(pid)
    end)

    Crank.Server.stop(pid)
  end

  test "Mode B turn: one Crank.turn/2 call/return on a TaskSupervisor child" do
    {:ok, pid} =
      Crank.Server.start_link(Probe, [], resource_limits: [turn_timeout: 1_000])

    on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)
    sup = Process.whereis(Crank.TaskSupervisor)
    assert is_pid(sup)

    with_session(fn session ->
      exec(fn ->
        :trace.process(session, sup, true, [:call, :set_on_spawn, :procs])
      end)

      assert Crank.Server.turn(pid, :go) == :done
      {events, worker} = flush_supervisor_child(session, sup, pid)

      returned =
        assert_paired(events, worker, {Crank, :turn, 2}, fn
          {Crank, :turn, [%Crank{module: Probe}, :go]} -> true
          _ -> false
        end)

      assert returned == stored_machine(pid)
      assert mfa_call_count(events, pid, {Crank, :turn, 2}) == 0
    end)

    Crank.Server.stop(pid)
  end

  test "resume: one Crank.resume/1 call/return matching the stored machine" do
    snap = Probe |> Crank.new() |> Crank.snapshot()

    with_session(fn session ->
      {pid, events} =
        traced_start(session, fn -> Crank.Server.resume(snap) end)

      on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

      returned =
        assert_paired(events, pid, {Crank, :resume, 1}, fn
          {Crank, :resume, [%{module: Probe} | _]} -> true
          _ -> false
        end)

      assert returned == stored_machine(pid)
      Crank.Server.stop(pid)
    end)
  end

  defp stored_machine(pid) do
    {state, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    assert state == machine.state
    machine
  end

  defp with_session(fun) do
    name = :"crank_authority_#{System.unique_integer([:positive])}"
    parent = self()

    session =
      exec(fn ->
        s = :trace.session_create(name, parent, [])

        Enum.each(@traced, fn mfa ->
          1 = :trace.function(s, mfa, @return_trace, [])
        end)

        s
      end)

    try do
      fun.(session)
    after
      exec(fn -> :trace.session_destroy(session) end)
      _ = flush_mailbox_traces()
    end
  end

  defp traced_start(session, start_fun) do
    parent = self()

    helper =
      spawn(fn ->
        receive do
          :go -> send(parent, {:started, start_fun.()})
        end
      end)

    exec(fn ->
      :trace.process(session, helper, true, [:call, :set_on_spawn])
    end)

    send(helper, :go)

    pid =
      receive do
        {:started, {:ok, server}} -> server
      after
        2_000 -> flunk("server did not start")
      end

    events = flush_pids(session, [helper, pid])
    {pid, events}
  end

  defp flush_pids(session, pids) do
    refs =
      Map.new(Enum.uniq(pids), fn pid ->
        {pid, :trace.delivered(session, pid)}
      end)

    collect_flushes(refs, MapSet.new(Map.keys(refs)), [])
  end

  defp collect_flushes(refs, pending, acc) do
    if MapSet.size(pending) == 0 do
      Enum.reverse(acc)
    else
      receive do
        {:trace_delivered, pid, ref} ->
          if Map.get(refs, pid) == ref do
            collect_flushes(refs, MapSet.delete(pending, pid), acc)
          else
            collect_flushes(refs, pending, acc)
          end

        {:trace, _, _, _} = msg ->
          collect_flushes(refs, pending, [msg | acc])

        {:trace, _, _, _, _} = msg ->
          collect_flushes(refs, pending, [msg | acc])

        {:trace, _, _, _, _, _} = msg ->
          collect_flushes(refs, pending, [msg | acc])
      after
        5_000 ->
          flunk("trace flush did not confirm; pending=#{inspect(MapSet.to_list(pending))}")
      end
    end
  end

  defp flush_supervisor_child(session, sup, server_pid) do
    events = flush_pids(session, [sup])
    workers = spawned_by(events, sup)
    assert workers != [], "TaskSupervisor did not spawn a traced child"

    child_events =
      Enum.reduce(workers, events, fn worker, acc ->
        acc ++ flush_pids(session, [worker])
      end)

    worker =
      Enum.find(workers, fn w ->
        mfa_call_count(child_events, w, {Crank, :turn, 2}) == 1
      end)

    assert worker, "no TaskSupervisor child called Crank.turn/2"
    refute worker == server_pid
    {child_events, worker}
  end

  defp spawned_by(events, parent) do
    events
    |> Enum.flat_map(fn
      {:trace, ^parent, :spawn, child, _mfa} when is_pid(child) -> [child]
      {:trace, ^parent, :spawn_link, child, _mfa} when is_pid(child) -> [child]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp assert_paired(events, pid, {mod, fun, arity}, call_match) do
    calls =
      Enum.filter(events, fn
        {:trace, ^pid, :call, mfa} -> call_match.(mfa)
        _ -> false
      end)

    returns =
      Enum.flat_map(events, fn
        {:trace, ^pid, :return_from, {^mod, ^fun, ^arity}, ret} -> [ret]
        _ -> []
      end)

    assert length(calls) == 1,
           "expected 1 #{inspect({mod, fun, arity})} call on #{inspect(pid)}, got #{length(calls)} in #{inspect(events, limit: 20)}"

    assert length(returns) == 1,
           "expected 1 #{inspect({mod, fun, arity})} return on #{inspect(pid)}, got #{length(returns)}"

    hd(returns)
  end

  defp refute_mfa(events, {mod, fun, arity}) do
    assert mfa_call_count(events, :any, {mod, fun, arity}) == 0
    assert mfa_return_count(events, {mod, fun, arity}) == 0
  end

  defp mfa_call_count(events, :any, {mod, fun, arity}) do
    Enum.count(events, fn
      {:trace, _pid, :call, {^mod, ^fun, args}} when is_list(args) and length(args) == arity ->
        true

      {:trace, _pid, :call, {^mod, ^fun, ^arity}} ->
        true

      _ ->
        false
    end)
  end

  defp mfa_call_count(events, pid, {mod, fun, arity}) do
    Enum.count(events, fn
      {:trace, ^pid, :call, {^mod, ^fun, args}} when is_list(args) and length(args) == arity ->
        true

      {:trace, ^pid, :call, {^mod, ^fun, ^arity}} ->
        true

      _ ->
        false
    end)
  end

  defp mfa_return_count(events, {mod, fun, arity}) do
    Enum.count(events, fn
      {:trace, _pid, :return_from, {^mod, ^fun, ^arity}, _} -> true
      _ -> false
    end)
  end

  defp flush_mailbox_traces do
    receive do
      {:trace, _, _, _} -> flush_mailbox_traces()
      {:trace, _, _, _, _} -> flush_mailbox_traces()
      {:trace, _, _, _, _, _} -> flush_mailbox_traces()
      {:trace_delivered, _, _} -> flush_mailbox_traces()
    after
      0 -> :ok
    end
  end

  # Was `Crank.PurityTrace.Coordinator.exec/1`, which serialised every
  # `:trace.*` call because concurrent callers silently drop trace events.
  # This test is `async: false` and is the only tracer running, so calling
  # directly is equivalent.
  defp exec(fun) when is_function(fun, 0), do: fun.()
end
