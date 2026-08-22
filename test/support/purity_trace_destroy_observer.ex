defmodule Crank.PurityTraceTest.DestroyObserver do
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
    trace_owner = trace_owner(coordinator)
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
        {:trace, ^trace_owner, :call, {:trace, :session_destroy, [_session]}}, {a, t, f} ->
          {a + 1, t, f}

        {:trace, ^trace_owner, :return_from, {:trace, :session_destroy, 1}, true}, {a, t, f} ->
          {a, t + 1, f}

        {:trace, ^trace_owner, :return_from, {:trace, :session_destroy, 1}, false}, {a, t, f} ->
          {a, t, f + 1}

        _, acc ->
          acc
      end)

    %{attempts: attempts, trues: trues, falses: falses}
  end

  defp trace_owner(coordinator) do
    case :sys.get_state(coordinator) do
      %{vault: %{pid: vault}} when is_pid(vault) -> vault
      _other -> coordinator
    end
  catch
    :exit, _reason -> coordinator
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
