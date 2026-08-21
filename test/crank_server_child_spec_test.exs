defmodule Crank.ServerChildSpecTest do
  use ExUnit.Case, async: true

  alias Crank.Examples.Door

  describe "Crank.Server.child_spec/1" do
    test "a module alone starts with empty args and default restart" do
      spec = Crank.Server.child_spec(Door)

      assert spec.id == Door
      assert spec.restart == :permanent
      assert spec.shutdown == 5_000
      assert spec.start == {Crank.Server, :start_link, [Door, [], []]}
    end

    test "{module, args} forwards args and leaves opts empty" do
      spec = Crank.Server.child_spec({Door, [price: 75]})
      assert spec.start == {Crank.Server, :start_link, [Door, [price: 75], []]}
    end

    test "{module, args, opts} pops restart/shutdown out of start_link opts" do
      spec =
        Crank.Server.child_spec(
          {Door, [], [name: :door_spec, restart: :transient, shutdown: 1_000]}
        )

      assert spec.restart == :transient
      assert spec.shutdown == 1_000
      assert spec.start == {Crank.Server, :start_link, [Door, [], [name: :door_spec]]}
    end
  end

  describe "use Crank does not inject child_spec" do
    test "the machine module has no child_spec/1" do
      refute function_exported?(Door, :child_spec, 1)
    end
  end

  describe "Supervisor" do
    test "starts the machine as {Crank.Server, {Mod, args}}" do
      {:ok, sup} =
        Supervisor.start_link([{Crank.Server, {Door, []}}], strategy: :one_for_one)

      [{Door, pid, :worker, _}] = Supervisor.which_children(sup)
      assert Crank.Server.reading(pid) == :locked
      assert :unlocked == Crank.Server.turn(pid, :unlock)
      Supervisor.stop(sup)
    end
  end
end
