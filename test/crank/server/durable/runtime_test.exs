defmodule Crank.Server.Durable.RuntimeTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Server.Durable.Runtime

  defp intent(visit, want, opts \\ []) do
    machine_id = Keyword.get(opts, :machine_id, :door)
    due_at = Keyword.get(opts, :due_at, 1_000)

    %{
      id: Journal.effect_id(machine_id, visit, want),
      want: want,
      due_at: due_at,
      delivery: :on_transition
    }
  end

  describe "cause/3" do
    test "call, cast, and info wrappers are domain data" do
      live = intent(0, {:after, 10, :t})
      wrapper = {:crank_effect, live.id, :t}
      assert :none = Runtime.cause(:cast, wrapper, [live])
      assert :none = Runtime.cause({:call, :from}, wrapper, [live])
      assert :none = Runtime.cause(:info, wrapper, [live])
    end

    test "state_timeout matches anonymous after by ===" do
      live = intent(0, {:after, 10, :t})

      assert {:delivered, live.id, :t} ==
               Runtime.cause(:state_timeout, {:crank_effect, live.id, :t}, [live])
    end

    test "named nil is {:timeout, nil}, not anonymous" do
      named_nil = intent(0, {:after, nil, 10, :t})
      anon = intent(1, {:after, 10, :t})
      refute named_nil.id === anon.id

      assert {:delivered, named_nil.id, :t} ==
               Runtime.cause({:timeout, nil}, {:crank_effect, named_nil.id, :t}, [named_nil])

      assert_raise ArgumentError, fn ->
        Runtime.cause(:state_timeout, {:crank_effect, named_nil.id, :t}, [named_nil])
      end
    end

    test "stale id is ignored; present mismatch fails" do
      live = intent(0, {:after, 10, :t})
      stale = Journal.effect_id(:door, 9, {:after, 10, :gone})
      assert :none = Runtime.cause(:state_timeout, {:crank_effect, stale, :gone}, [live])

      assert_raise ArgumentError, fn ->
        Runtime.cause(:state_timeout, {:crank_effect, live.id, :other}, [live])
      end
    end

    test "internal envelope matches live :next" do
      nxt = intent(0, {:next, :go})

      assert {:delivered, nxt.id, :go} ==
               Runtime.cause(:internal, {:crank_effect, nxt.id, :go}, [nxt])
    end
  end

  describe "compile_arms/2" do
    test "carried id is not rearmed; removed slots cancel" do
      first = intent(0, {:after, 10, :a}, due_at: 5_000)
      named = intent(0, {:after, :beat, 10, :b}, due_at: 6_000)
      later = intent(1, {:after, 10, :c}, due_at: 7_000)

      {actions, armed} =
        Runtime.compile_arms(
          [{:arm_timer, first, 4_000}, {:arm_timer, named, 5_000}],
          Runtime.new_armed()
        )

      assert {:state_timeout, 4_000, {:crank_effect, first.id, :a}} in actions
      assert {{:timeout, :beat}, 5_000, {:crank_effect, named.id, :b}} in actions
      assert armed.anonymous === first.id
      assert armed.named[:beat] === named.id

      {carried, armed2} =
        Runtime.compile_arms([{:arm_timer, first, 3_000}, {:arm_timer, named, 4_000}], armed)

      assert carried == []
      assert armed2 == armed

      {replaced, armed3} = Runtime.compile_arms([{:arm_timer, later, 1_000}], armed2)
      assert {:state_timeout, :cancel} in replaced
      assert {{:timeout, :beat}, :cancel} in replaced
      assert {:state_timeout, 1_000, {:crank_effect, later.id, :c}} in replaced
      assert armed3.anonymous === later.id
      assert armed3.named == %{}
    end
  end
end
