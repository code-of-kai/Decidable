defmodule Crank.ServerRegistryTest do
  use ExUnit.Case, async: true

  defmodule Door do
    use Crank

    @impl true
    def start(_), do: {:ok, :locked, %{}}

    @impl true
    def turn(:unlock, :locked, m), do: {:next, :unlocked, m}
    def turn(:lock, :unlocked, m), do: {:next, :locked, m}
  end

  setup do
    name = :"crank_reg_#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.start_link(keys: :unique, name: name)
    {:ok, registry: name}
  end

  test "turn/2 and reading/1 route by via-tuple", %{registry: registry} do
    via_a = {:via, Registry, {registry, :door_a}}
    via_b = {:via, Registry, {registry, :door_b}}

    {:ok, pid_a} = Crank.Server.start_link(Door, [], name: via_a)
    {:ok, pid_b} = Crank.Server.start_link(Door, [], name: via_b)
    assert pid_a != pid_b

    assert Crank.Server.reading(via_a) == :locked
    assert Crank.Server.reading(via_b) == :locked

    assert Crank.Server.turn(via_a, :unlock) == :unlocked
    assert Crank.Server.reading(via_a) == :unlocked
    assert Crank.Server.reading(via_b) == :locked

    assert Crank.Server.turn(via_b, :unlock) == :unlocked
    assert Crank.Server.reading(via_b) == :unlocked

    Crank.Server.stop(via_a)
    Crank.Server.stop(via_b)
  end
end
