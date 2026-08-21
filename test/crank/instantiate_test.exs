defmodule Crank.InstantiateTest do
  use ExUnit.Case, async: true

  defmodule Armed do
    @moduledoc false
    use Crank

    @impl true
    def start(opts), do: {:ok, :armed, %{id: opts[:id]}}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(:armed, memory), do: [{:after, 1_000, {:check, memory.id}}]
    def wants(_state, _memory), do: []
  end

  defmodule StopStart do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:stop, :bad_config}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule InvalidStart do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: :nope

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule MissingTurn do
    @moduledoc false
    def start(_), do: {:ok, :idle, %{}}
  end

  defmodule MissingStart do
    @moduledoc false
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule MissingBoth do
    @moduledoc false
  end

  defmodule RaiseStart do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: raise("start boom")

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule ThrowStart do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: throw(:start_throw)

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule ExitStart do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: exit(:start_exit)

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}
  end

  defmodule RaiseWants do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(_state, _memory), do: raise("wants boom")
  end

  defmodule ThrowWants do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(_state, _memory), do: throw(:wants_throw)
  end

  defmodule ExitWants do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :idle, %{}}

    @impl true
    def turn(_event, _state, memory), do: {:stay, memory}

    @impl true
    def wants(_state, _memory), do: exit(:wants_exit)
  end

  describe "instantiate/2" do
    test "returns {:ok, %Crank{}} with state, memory, and wants populated" do
      assert {:ok, %Crank{} = machine} = Crank.instantiate(Armed, id: 7)
      assert machine.module == Armed
      assert machine.state == :armed
      assert machine.memory == %{id: 7}
      assert machine.wants == [{:after, 1_000, {:check, 7}}]
      assert machine.wants == Armed.wants(machine.state, machine.memory)
      assert machine.engine == :running
      assert machine.visit_seq == 0
    end

    test "returns {:stop, reason} when start/1 returns {:stop, reason}" do
      assert {:stop, :bad_config} = Crank.instantiate(StopStart)
    end

    test "returns {:error, {:invalid_start_result, result}} for an invalid start/1 return" do
      assert {:error, {:invalid_start_result, :nope}} = Crank.instantiate(InvalidStart)
    end

    test "returns {:error, {:module_unavailable, module, reason}} for a missing module" do
      assert {:error, {:module_unavailable, NonexistentModuleXYZ, :nofile}} =
               Crank.instantiate(NonexistentModuleXYZ)
    end

    test "returns {:error, {:missing_callback, mod, :turn, 3}} when turn/3 is missing" do
      assert {:error, {:missing_callback, MissingTurn, :turn, 3}} =
               Crank.instantiate(MissingTurn)
    end

    test "returns {:error, {:missing_callback, mod, :start, 1}} when start/1 is missing" do
      assert {:error, {:missing_callback, MissingStart, :start, 1}} =
               Crank.instantiate(MissingStart)
    end

    test "checks turn/3 before start/1 when both callbacks are missing" do
      assert {:error, {:missing_callback, MissingBoth, :turn, 3}} =
               Crank.instantiate(MissingBoth)
    end

    test "propagates start/1 raise without wrapping" do
      assert_raise RuntimeError, "start boom", fn ->
        Crank.instantiate(RaiseStart)
      end
    end

    test "propagates start/1 throw without wrapping" do
      assert :start_throw == catch_throw(Crank.instantiate(ThrowStart))
    end

    test "propagates start/1 exit without wrapping" do
      assert :start_exit == catch_exit(Crank.instantiate(ExitStart))
    end

    test "propagates initial wants/2 raise after {:ok, state, memory}" do
      assert_raise RuntimeError, "wants boom", fn ->
        Crank.instantiate(RaiseWants)
      end
    end

    test "propagates initial wants/2 throw after {:ok, state, memory}" do
      assert :wants_throw == catch_throw(Crank.instantiate(ThrowWants))
    end

    test "propagates initial wants/2 exit after {:ok, state, memory}" do
      assert :wants_exit == catch_exit(Crank.instantiate(ExitWants))
    end
  end

  describe "new/2" do
    test "raises ArgumentError when start/1 returns {:stop, reason}" do
      assert_raise ArgumentError, ~r/returned \{:stop, :bad_config\}/, fn ->
        Crank.new(StopStart)
      end
    end

    test "raises ArgumentError for an invalid start/1 result" do
      assert_raise ArgumentError, ~r/returned invalid result: :nope/, fn ->
        Crank.new(InvalidStart)
      end
    end

    test "raises ArgumentError when turn/3 is missing" do
      assert_raise ArgumentError, ~r/missing turn\/3/, fn ->
        Crank.new(MissingTurn)
      end
    end

    test "raises ArgumentError when start/1 is missing" do
      assert_raise ArgumentError, ~r/missing start\/1/, fn ->
        Crank.new(MissingStart)
      end
    end

    test "raises ArgumentError when the module cannot be loaded" do
      assert_raise ArgumentError, ~r/cannot be loaded \(:nofile\)/, fn ->
        Crank.new(NonexistentModuleXYZ)
      end
    end

    test "does not wrap start/1 raise" do
      assert_raise RuntimeError, "start boom", fn ->
        Crank.new(RaiseStart)
      end
    end

    test "does not wrap start/1 throw" do
      assert :start_throw == catch_throw(Crank.new(ThrowStart))
    end

    test "does not wrap start/1 exit" do
      assert :start_exit == catch_exit(Crank.new(ExitStart))
    end

    test "does not wrap initial wants/2 raise" do
      assert_raise RuntimeError, "wants boom", fn ->
        Crank.new(RaiseWants)
      end
    end

    test "does not wrap initial wants/2 throw" do
      assert :wants_throw == catch_throw(Crank.new(ThrowWants))
    end

    test "does not wrap initial wants/2 exit" do
      assert :wants_exit == catch_exit(Crank.new(ExitWants))
    end
  end
end
