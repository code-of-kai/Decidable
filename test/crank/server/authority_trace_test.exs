defmodule Crank.Server.AuthorityTraceTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace.Coordinator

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

  test "Mode A start calls Crank.instantiate/2, not Crank.new/2" do
    with_session(fn session ->
      {pid, events} =
        traced_start(session, fn -> Crank.Server.start_link(Probe, []) end)

      on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

      assert instantiate_call?(events, pid)
      refute new_call?(events)
      Crank.Server.stop(pid)
    end)
  end

  test "Mode A turn calls Crank.turn/2 on the server pid" do
    {:ok, pid} = Crank.Server.start_link(Probe, [])
    on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

    with_session(fn session ->
      Coordinator.exec(fn -> :trace.process(session, pid, true, [:call]) end)
      assert Crank.Server.turn(pid, :go) == :done
      events = drain_traces(session)
      assert turn_call?(events, pid, :go)
    end)

    Crank.Server.stop(pid)
  end

  test "Mode B turn calls Crank.turn/2 on a TaskSupervisor worker" do
    {:ok, pid} =
      Crank.Server.start_link(Probe, [], resource_limits: [turn_timeout: 1_000])

    on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)
    sup = Process.whereis(Crank.TaskSupervisor)
    assert is_pid(sup)

    with_session(fn session ->
      Coordinator.exec(fn ->
        :trace.process(session, sup, true, [:call, :set_on_spawn])
      end)

      assert Crank.Server.turn(pid, :go) == :done
      events = drain_traces(session)
      assert turn_call_from_other?(events, pid, :go)
      refute turn_call?(events, pid, :go)
    end)

    Crank.Server.stop(pid)
  end

  test "resume calls Crank.resume/1 on the spawned adapter" do
    snap = Probe |> Crank.new() |> Crank.snapshot()

    with_session(fn session ->
      {pid, events} =
        traced_start(session, fn -> Crank.Server.resume(snap) end)

      on_exit(fn -> if Process.alive?(pid), do: Crank.Server.stop(pid) end)

      assert resume_call?(events, pid)
      Crank.Server.stop(pid)
    end)
  end

  defp with_session(fun) do
    name = :"crank_authority_#{System.unique_integer([:positive])}"
    parent = self()

    session =
      Coordinator.exec(fn ->
        s = :trace.session_create(name, parent, [])

        Enum.each(@traced, fn mfa ->
          1 = :trace.function(s, mfa, @return_trace, [])
        end)

        s
      end)

    try do
      fun.(session)
    after
      Coordinator.exec(fn -> :trace.session_destroy(session) end)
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

    Coordinator.exec(fn ->
      :trace.process(session, helper, true, [:call, :set_on_spawn])
    end)

    send(helper, :go)

    pid =
      receive do
        {:started, {:ok, server}} -> server
      after
        2_000 -> flunk("server did not start")
      end

    events = drain_traces(session)
    {pid, events}
  end

  defp drain_traces(session) do
    flush_ref = :trace.delivered(session, :all)
    collect_until_delivered(flush_ref, [])
  end

  defp collect_until_delivered(flush_ref, acc) do
    receive do
      {:trace_delivered, :all, ^flush_ref} -> Enum.reverse(acc)
      {:trace, _, _, _} = msg -> collect_until_delivered(flush_ref, [msg | acc])
      {:trace, _, _, _, _} = msg -> collect_until_delivered(flush_ref, [msg | acc])
    after
      5_000 -> flunk("trace flush did not confirm")
    end
  end

  defp flush_mailbox_traces do
    receive do
      {:trace, _, _, _} -> flush_mailbox_traces()
      {:trace, _, _, _, _} -> flush_mailbox_traces()
    after
      0 -> :ok
    end
  end

  defp instantiate_call?(events, server_pid) do
    Enum.any?(events, fn
      {:trace, ^server_pid, :call, {Crank, :instantiate, [Probe, _]}} ->
        true

      {:trace, ^server_pid, :return_from, {Crank, :instantiate, 2}, {:ok, %Crank{module: Probe}}} ->
        true

      _ ->
        false
    end)
  end

  defp new_call?(events) do
    Enum.any?(events, fn
      {:trace, _pid, :call, {Crank, :new, _}} -> true
      {:trace, _pid, :return_from, {Crank, :new, 2}, _} -> true
      _ -> false
    end)
  end

  defp resume_call?(events, server_pid) do
    Enum.any?(events, fn
      {:trace, ^server_pid, :call, {Crank, :resume, [%{module: Probe} | _]}} -> true
      {:trace, ^server_pid, :return_from, {Crank, :resume, 1}, %Crank{module: Probe}} -> true
      _ -> false
    end)
  end

  defp turn_call?(events, server_pid, event) do
    Enum.any?(events, fn
      {:trace, ^server_pid, :call, {Crank, :turn, [%Crank{module: Probe}, ^event]}} -> true
      {:trace, ^server_pid, :return_from, {Crank, :turn, 2}, %Crank{module: Probe}} -> true
      _ -> false
    end)
  end

  defp turn_call_from_other?(events, server_pid, event) do
    Enum.any?(events, fn
      {:trace, pid, :call, {Crank, :turn, [%Crank{module: Probe}, ^event]}}
      when pid != server_pid ->
        true

      {:trace, pid, :return_from, {Crank, :turn, 2}, %Crank{module: Probe}}
      when pid != server_pid ->
        true

      _ ->
        false
    end)
  end
end
