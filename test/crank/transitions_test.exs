defmodule Crank.TransitionsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Crank.Examples.VendingMachine
  alias Crank.Transitions

  @golden Path.expand("../fixtures/vending_machine.mmd", __DIR__)

  describe "assert_consistent/2" do
    test "passes on the vending machine example" do
      assert :ok ==
               Transitions.assert_consistent(VendingMachine,
                 start: [price: 75],
                 samples: %{
                   {:coin, :_} => {:coin, 100},
                   {:select, :_} => {:select, "A3"}
                 }
               )
    end

    test "fails on a deliberately wrong next-state fixture" do
      defmodule WrongNext do
        use Crank
        def start(_), do: {:ok, :idle, %{}}
        def turn(:go, :idle, m), do: {:next, :done, m}
        def transitions, do: [{:idle, :go, :nowhere}]
      end

      assert_raise ExUnit.AssertionError, ~r/could not be exercised/, fn ->
        Transitions.assert_consistent(WrongNext)
      end
    end

    test "fails on a reachable undeclared transition" do
      defmodule HiddenEdge do
        use Crank
        def start(_), do: {:ok, :idle, %{}}
        def turn(:go, :idle, m), do: {:next, :done, m}
        def turn(:skip, :idle, m), do: {:next, :done, m}
        def transitions, do: [{:idle, :go, :done}]
      end

      assert_raise ExUnit.AssertionError, ~r/undeclared transitions/, fn ->
        Transitions.assert_consistent(HiddenEdge, probe_events: [:go, :skip])
      end
    end
  end

  describe "mermaid/1" do
    test "vending machine output matches the golden file" do
      actual = Transitions.mermaid(VendingMachine)
      expected = File.read!(@golden)
      assert actual == expected
    end
  end

  describe "event_generator/1" do
    test "produces events drawn from the declared table" do
      gen =
        Transitions.event_generator(VendingMachine,
          samples: %{
            {:coin, :_} => {:coin, 25},
            {:select, :_} => {:select, "A3"}
          }
        )

      events = Enum.take(gen, 20)

      allowed = [{:coin, 25}, {:select, "A3"}, :refund, :dispensed]
      assert Enum.all?(events, &(&1 in allowed))
    end

    property "event sequences from the table can be folded through turn/2 without leaving the declared states" do
      check all(
              events <-
                Transitions.event_sequence_generator(VendingMachine,
                  max_length: 15,
                  samples: %{
                    {:coin, :_} => {:coin, 100},
                    {:select, :_} => {:select, "A3"}
                  }
                ),
              max_runs: 40
            ) do
        machine =
          Enum.reduce(events, Crank.new(VendingMachine, price: 75), fn event, m ->
            if Crank.can_turn?(m, event), do: Crank.turn(m, event), else: m
          end)

        assert machine.state in [:idle, :accepting, :dispensing]
      end
    end
  end
end
