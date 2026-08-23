defmodule Crank.PurityTrace.CoordinatorLifecycleTest do
  @moduledoc """
  Controls for where the purity-trace Coordinator lives.

  Purity tracing is a test-time facility: nothing on Crank's runtime path
  (`Crank.Server`, `Crank.Server.Durable`, `Crank.Recovery`) references it.
  Booting it with the application would put a process in every consumer's
  production release that their code never calls. These tests pin the
  contract that it appears on first use and not before.
  """
  use ExUnit.Case, async: false

  alias Crank.PurityTrace.Coordinator

  setup do
    :ok = Application.stop(:crank)
    {:ok, _started} = Application.ensure_all_started(:crank)

    # Leave the node as the rest of the suite expects to find it.
    on_exit(fn -> {:ok, _pid} = Coordinator.ensure_started() end)

    :ok
  end

  test "a freshly started :crank does NOT boot the Coordinator" do
    assert is_pid(Process.whereis(Crank.Supervisor)),
           "the application itself must still start"

    assert is_pid(Process.whereis(Crank.TaskSupervisor)),
           "Crank.Server's Mode B task supervisor is a genuine runtime dependency"

    refute Process.whereis(Coordinator),
           "a test-time facility must not boot in a consumer's release"

    refute Enum.any?(Supervisor.which_children(Crank.Supervisor), fn
             {Coordinator, _pid, _type, _mods} -> true
             _ -> false
           end),
           "the Coordinator must be absent from the tree, not merely unregistered"
  end

  test "the first trace starts it, and it is supervised from then on" do
    refute Process.whereis(Coordinator)

    assert {:ok, :traced, []} = Crank.PurityTrace.trace_pure(fn -> :traced end)

    pid = Process.whereis(Coordinator)
    assert is_pid(pid), "trace_pure/2 must start the Coordinator on demand"

    assert Enum.any?(Supervisor.which_children(Crank.Supervisor), fn
             {Coordinator, ^pid, _type, _mods} -> true
             _ -> false
           end),
           "started on demand, but not under supervision — a crash would not be restarted"
  end

  test "tracing still works normally once it has been started on demand" do
    assert {:ok, 4, []} = Crank.PurityTrace.trace_pure(fn -> 2 + 2 end)

    # `:rand.uniform/0` on first use in a process ALSO seeds the generator,
    # which writes `:rand_seed` into the process dictionary. The tracer is
    # right to report both; assert on what is present rather than on an exact
    # list, which would pin an incidental seeding detail.
    assert {:impurity, violations, trace} =
             Crank.PurityTrace.trace_pure(fn -> :rand.uniform() end)

    assert "CRANK_PURITY_007" in Enum.map(violations, & &1.code)
    assert {:call, {:rand, :uniform, 0}} in trace
  end

  test "ensure_started/0 is idempotent and safe under concurrent first use" do
    refute Process.whereis(Coordinator)

    results =
      1..25
      |> Task.async_stream(fn _ -> Coordinator.ensure_started() end,
        max_concurrency: 25,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, pid} when is_pid(pid), &1)),
           "every racing caller must get a pid, got: #{inspect(Enum.uniq(results))}"

    pids = results |> Enum.map(fn {:ok, pid} -> pid end) |> Enum.uniq()

    assert length(pids) == 1,
           "concurrent first use must converge on ONE Coordinator, got: #{inspect(pids)}"

    assert Process.whereis(Coordinator) == hd(pids)
  end
end
