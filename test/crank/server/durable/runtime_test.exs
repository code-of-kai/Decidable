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

  defp amo(visit, want) do
    %{
      id: Journal.effect_id(:door, visit, want),
      want: want,
      due_at: nil,
      delivery: :at_most_once
    }
  end

  describe "cause/3" do
    test "call, cast, and info wrappers are domain data" do
      live = intent(0, {:after, 10, :t})
      wrapper = {:crank_effect, live.id, :t}
      assert :domain = Runtime.cause(:cast, wrapper, [live])
      assert :domain = Runtime.cause({:call, :from}, wrapper, [live])
      assert :domain = Runtime.cause(:info, wrapper, [live])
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
      assert :stale = Runtime.cause(:state_timeout, {:crank_effect, stale, :gone}, [live])

      assert_raise ArgumentError, fn ->
        Runtime.cause(:state_timeout, {:crank_effect, live.id, :other}, [live])
      end
    end

    test "internal :next envelope matches live :next" do
      nxt = intent(0, {:next, :go})

      assert {:delivered, nxt.id, :go} ==
               Runtime.cause(:internal, {:crank_effect, :next, nxt.id, :go}, [nxt])
    end

    test "internal :expired envelope matches an expired timer" do
      expired = intent(0, {:after, 10, :due}, due_at: 500)

      assert {:delivered, expired.id, :due} ==
               Runtime.cause(:internal, {:crank_effect, :expired, expired.id, :due}, [expired])
    end

    test "internal :expired envelope matches a named expired timer" do
      named = intent(0, {:after, :beat, 10, :tick}, due_at: 500)

      assert {:delivered, named.id, :tick} ==
               Runtime.cause(:internal, {:crank_effect, :expired, named.id, :tick}, [named])
    end

    test "internal send is rejected" do
      send_i = amo(0, {:send, :mailbox, :a})

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, {:crank_effect, :expired, send_i.id, :a}, [send_i])
      end
    end

    test "internal telemetry is rejected" do
      telem = amo(0, {:telemetry, [:crank, :test], %{}, %{}})

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, {:crank_effect, :next, telem.id, :x}, [telem])
      end
    end

    test "malformed actual wrappers raise" do
      live = intent(0, {:after, 10, :t})

      assert_raise ArgumentError, fn ->
        Runtime.cause(:state_timeout, :t, [live])
      end

      assert_raise ArgumentError, fn ->
        Runtime.cause({:timeout, :beat}, :t, [live])
      end

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, :go, [live])
      end
    end

    test "unknown non-call/cast/info event types fail closed" do
      live = intent(0, {:after, 10, :t})

      assert_raise ArgumentError, fn ->
        Runtime.cause(:enter, :t, [live])
      end

      assert_raise ArgumentError, fn ->
        Runtime.cause(:timeout, :t, [live])
      end

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, {:crank_effect, live.id, :t}, [live])
      end
    end

    test "origin-swap :next on a timer and :expired on a next fail" do
      timer = intent(0, {:after, 10, :due}, due_at: 500)
      nxt = intent(0, {:next, :go})

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, {:crank_effect, :next, timer.id, :due}, [timer])
      end

      assert_raise ArgumentError, fn ->
        Runtime.cause(:internal, {:crank_effect, :expired, nxt.id, :go}, [nxt])
      end
    end
  end

  describe "compile_arms/4" do
    test "carried id is not rearmed; removed slots cancel" do
      first = intent(0, {:after, 10, :a}, due_at: 5_000)
      named = intent(0, {:after, :beat, 10, :b}, due_at: 6_000)
      later = intent(1, {:after, 10, :c}, due_at: 7_000)

      {actions, armed} =
        Runtime.compile_arms(
          [{:arm_timer, first, 4_000}, {:arm_timer, named, 5_000}],
          Runtime.new_armed(),
          [first, named]
        )

      assert {:state_timeout, 4_000, {:crank_effect, first.id, :a}} in actions
      assert {{:timeout, :beat}, 5_000, {:crank_effect, named.id, :b}} in actions
      assert armed.anonymous === first.id
      assert armed.named[:beat] === named.id

      {carried, armed2} =
        Runtime.compile_arms(
          [{:arm_timer, first, 3_000}, {:arm_timer, named, 4_000}],
          armed,
          [first, named]
        )

      assert carried == []
      assert armed2 == armed

      {replaced, armed3} = Runtime.compile_arms([{:arm_timer, later, 1_000}], armed2, [later])
      assert {:state_timeout, :cancel} in replaced
      assert {{:timeout, :beat}, :cancel} in replaced
      assert {:state_timeout, 1_000, {:crank_effect, later.id, :c}} in replaced
      assert armed3.anonymous === later.id
      assert armed3.named == %{}
    end

    test "due-first retains a carried future timer" do
      expired = intent(0, {:after, 10, :due}, due_at: 500)
      future = intent(0, {:after, :beat, 10, :later}, due_at: 5_000)

      {_armed_actions, armed} =
        Runtime.compile_arms(
          [{:arm_timer, expired, 1}, {:arm_timer, future, 4_000}],
          Runtime.new_armed(),
          [expired, future]
        )

      {actions, armed2} =
        Runtime.compile_arms([{:deliver_expired, expired}], armed, [expired, future])

      assert {:next_event, :internal, {:crank_effect, :expired, expired.id, :due}} in actions
      assert {:state_timeout, :cancel} in actions
      refute Enum.any?(actions, &match?({{:timeout, :beat}, :cancel}, &1))

      refute Enum.any?(
               actions,
               &match?({{:timeout, :beat}, remaining, _} when remaining != :cancel, &1)
             )

      assert armed2.named[:beat] === future.id
      assert armed2.anonymous == nil
    end

    test "due-first cancels a removed or replaced timer" do
      expired = intent(0, {:after, 10, :due}, due_at: 500)
      old = intent(0, {:after, :beat, 10, :old}, due_at: 5_000)
      replaced = intent(1, {:after, :beat, 10, :new}, due_at: 6_000)

      {_armed_actions, armed} =
        Runtime.compile_arms(
          [{:arm_timer, expired, 1}, {:arm_timer, old, 4_000}],
          Runtime.new_armed(),
          [expired, old]
        )

      {actions, armed2} =
        Runtime.compile_arms([{:deliver_expired, expired}], armed, [expired, replaced])

      assert {:state_timeout, :cancel} in actions
      assert {{:timeout, :beat}, :cancel} in actions

      refute Enum.any?(
               actions,
               &match?({{:timeout, :beat}, remaining, _} when remaining != :cancel, &1)
             )

      assert armed2.named == %{}
      assert armed2.anonymous == nil
    end

    test "manual clock cancels and clears armed state and still emits next_event" do
      expired = intent(0, {:after, 10, :due}, due_at: 500)
      future = intent(0, {:after, :beat, 10, :later}, due_at: 5_000)

      {native, armed} =
        Runtime.compile_arms(
          [{:arm_timer, future, 4_000}],
          Runtime.new_armed(),
          [future]
        )

      assert {{:timeout, :beat}, 4_000, {:crank_effect, future.id, :later}} in native

      {manual_arms, manual_armed} =
        Runtime.compile_arms(
          [{:arm_timer, expired, 1}, {:arm_timer, future, 4_000}],
          Runtime.new_armed(),
          [expired, future],
          clock: :manual
        )

      assert manual_arms == []
      assert manual_armed == Runtime.new_armed()

      {manual_due, armed2} =
        Runtime.compile_arms(
          [{:deliver_expired, expired}, {:arm_timer, future, 4_000}],
          armed,
          [expired, future],
          clock: {Crank.Clock.Manual, :clock}
        )

      assert {:next_event, :internal, {:crank_effect, :expired, expired.id, :due}} in manual_due
      assert {{:timeout, :beat}, :cancel} in manual_due

      refute Enum.any?(
               manual_due,
               &match?({:state_timeout, remaining, _} when remaining != :cancel, &1)
             )

      refute Enum.any?(
               manual_due,
               &match?({{:timeout, :beat}, remaining, _} when remaining != :cancel, &1)
             )

      assert armed2 == Runtime.new_armed()
    end

    test "compile_arms concatenates cancels, then next_events, then arms" do
      expired = intent(0, {:after, 10, :due}, due_at: 500)
      old = intent(0, {:after, :beat, 10, :old}, due_at: 5_000)
      later = intent(1, {:after, 10, :c}, due_at: 7_000)

      {_primed, armed} =
        Runtime.compile_arms(
          [{:arm_timer, expired, 1}, {:arm_timer, old, 4_000}],
          Runtime.new_armed(),
          [expired, old]
        )

      {actions, _armed} =
        Runtime.compile_arms(
          [{:deliver_expired, expired}, {:arm_timer, later, 1_000}],
          armed,
          [later]
        )

      cancels =
        Enum.take_while(actions, fn
          {:state_timeout, :cancel} -> true
          {{:timeout, _}, :cancel} -> true
          _ -> false
        end)

      rest = Enum.drop(actions, length(cancels))

      nexts =
        Enum.take_while(rest, fn
          {:next_event, :internal, _} -> true
          _ -> false
        end)

      arms = Enum.drop(rest, length(nexts))
      assert actions == cancels ++ nexts ++ arms
      assert {:state_timeout, :cancel} in cancels
      assert {{:timeout, :beat}, :cancel} in cancels
      assert nexts == [{:next_event, :internal, {:crank_effect, :expired, expired.id, :due}}]
      assert arms == [{:state_timeout, 1_000, {:crank_effect, later.id, :c}}]
    end

    test "queue_next compiles to a tagged internal next_event" do
      nxt = intent(0, {:next, :go})

      {actions, armed} = Runtime.compile_arms([{:queue_next, nxt}], Runtime.new_armed(), [nxt])

      assert actions == [{:next_event, :internal, {:crank_effect, :next, nxt.id, :go}}]
      assert armed == Runtime.new_armed()
    end

    test "origin-swap compile does not share an internal envelope" do
      timer = intent(0, {:after, 10, :due}, due_at: 500)
      nxt = intent(0, {:next, :go})

      assert_raise ArgumentError, fn ->
        Runtime.compile_arms([{:queue_next, timer}], Runtime.new_armed(), [timer])
      end

      assert_raise ArgumentError, fn ->
        Runtime.compile_arms([{:deliver_expired, nxt}], Runtime.new_armed(), [nxt])
      end
    end
  end
end
