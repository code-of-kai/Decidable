defmodule Crank.Server.EffectsTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Journal.ETS
  alias Crank.Server.Effects

  defmodule Fixed do
    @moduledoc false
    def unix_ms(n), do: n
    def monotonic(n), do: n
  end

  defp ctx(opts \\ []) do
    %{
      journal: Keyword.get(opts, :journal),
      id: Keyword.get(opts, :id, :m),
      visit_seq: Keyword.get(opts, :visit_seq, 1),
      delivery: Keyword.get(opts, :delivery, :at_least_once),
      clock: Keyword.get(opts, :clock, {Crank.Clock.Native, nil})
    }
  end

  describe "rearm/2 with a deadline that moved into the future" do
    # arm_timeout stores kind: :internal WITH a deadline when a want fires
    # immediately (remaining == 0). rearm/2's first clause matches on the
    # presence of :deadline, so that entry reaches timeout_actions/5 as
    # :internal. If the clock has since moved backwards -- a corrected clock,
    # or a snapshot resumed on a node whose peer ran ahead -- remaining is
    # positive again and no cond branch matches.
    #
    # This is the durable resume path, so the crash lands exactly where the
    # feature promises to work: coming back after a restart.
    test "an immediate effect whose deadline is now in the future still re-arms" do
      id = Journal.effect_id(:m, 1, {:after, 0, :tick})

      restored = %{
        id => %{id: id, want: {:after, 0, :tick}, event: :tick, kind: :internal, deadline: 10_000}
      }

      actions = Effects.rearm(restored, ctx(clock: {Fixed, 5_000}))

      assert actions == [{:next_event, :internal, Effects.envelope(id, :tick)}],
             "an effect already decided to be immediate must stay immediate"
    end

    test "NEGATIVE CONTROL: a state timeout with a future deadline arms a timer" do
      id = Journal.effect_id(:m, 1, {:after, 10_000, :tick})

      restored = %{
        id => %{
          id: id,
          want: {:after, 10_000, :tick},
          event: :tick,
          kind: :state,
          deadline: 10_000
        }
      }

      actions = Effects.rearm(restored, ctx(clock: {Fixed, 5_000}))

      assert actions == [{:state_timeout, 5_000, Effects.envelope(id, :tick)}]
    end
  end

  describe "pending is keyed by effect id" do
    test "two wants that share a gen_statem payload both stay pending" do
      next = {:next, :tick}
      expired = {:after, 0, :tick}
      next_id = Journal.effect_id(:m, 1, next)
      expired_id = Journal.effect_id(:m, 1, expired)

      {actions, pending} = Effects.interpret([next, expired], ctx())

      assert map_size(pending) == 2
      assert Map.has_key?(pending, next_id)
      assert Map.has_key?(pending, expired_id)

      assert {:next_event, :internal, {:crank_effect, next_id, :tick}} in actions
      assert {:next_event, :internal, {:crank_effect, expired_id, :tick}} in actions
    end

    test "note_delivered of one id leaves the other" do
      next = {:next, :tick}
      expired = {:after, 0, :tick}
      next_id = Journal.effect_id(:m, 1, next)
      expired_id = Journal.effect_id(:m, 1, expired)
      journal = ETS.new()

      {_actions, pending} = Effects.interpret([next, expired], ctx(journal: journal))
      rest = Effects.note_delivered(pending, next_id, journal)

      assert Journal.fired?(journal, next_id)
      refute Journal.fired?(journal, expired_id)
      assert Map.has_key?(rest, expired_id)
      refute Map.has_key?(rest, next_id)
    end
  end

  describe "named timeout replace and cancel" do
    test "re-arming the same name drops the previous pending row" do
      first_id = Journal.effect_id(:m, 1, {:after, :t, 1_000, :a})
      second_id = Journal.effect_id(:m, 2, {:after, :t, 2_000, :b})

      {_a1, p1} = Effects.interpret([{:after, :t, 1_000, :a}], ctx(visit_seq: 1))
      {_a2, p2} = Effects.interpret([{:after, :t, 2_000, :b}], ctx(visit_seq: 2))
      merged = Effects.apply_pending(p1, [], p2)

      assert Map.has_key?(merged, second_id)
      refute Map.has_key?(merged, first_id)
    end

    test "same name and same id keeps the restored deadline" do
      want = {:after, :t, 60_000, :a}
      id = Journal.effect_id(:m, 1, want)
      clock = {Fixed, 55_000}
      old = %{id => %{id: id, want: want, deadline: 60_000, event: :a, kind: {:named, :t}}}
      {_a, declared} = Effects.interpret([want], ctx(visit_seq: 1, clock: clock))
      merged = Effects.apply_pending(old, [], declared)

      assert merged[id].deadline == 60_000
    end

    test "cancel drops a named pending row, records fired, and deletes deadline" do
      journal = ETS.new()
      want = {:after, :t, 1_000, :a}
      id = Journal.effect_id(:m, 1, want)
      {_a1, p1} = Effects.interpret([want], ctx(journal: journal, visit_seq: 1))
      assert {:ok, _} = Journal.get_deadline(journal, id)

      {actions, p2} = Effects.interpret([{:cancel, :t}], ctx(journal: journal, visit_seq: 2))
      merged = Effects.apply_pending(p1, actions, p2, journal)

      assert merged == %{}
      assert [{{:timeout, :t}, :cancel}] == actions
      assert Journal.fired?(journal, id)
      assert :error == Journal.get_deadline(journal, id)
    end
  end

  describe "plan_resume/3" do
    test "same anonymous id emits one remaining-duration action and keeps the deadline" do
      want = {:after, 60_000, :timeout}
      id = Journal.effect_id(:m, 1, want)

      restored = %{
        id => %{id: id, want: want, deadline: 60_000, event: :timeout, kind: :state}
      }

      {actions, pending} =
        Effects.plan_resume(restored, [want], ctx(visit_seq: 1, clock: {Fixed, 55_000}))

      assert pending[id].deadline == 60_000
      assert map_size(pending) == 1
      assert [{:state_timeout, 5_000, {:crank_effect, ^id, :timeout}}] = actions
    end

    test "same named id emits one remaining-duration action and keeps the deadline" do
      want = {:after, :shot, 60_000, :fired}
      id = Journal.effect_id(:m, 1, want)

      restored = %{
        id => %{id: id, want: want, deadline: 60_000, event: :fired, kind: {:named, :shot}}
      }

      {actions, pending} =
        Effects.plan_resume(restored, [want], ctx(visit_seq: 1, clock: {Fixed, 55_000}))

      assert pending[id].deadline == 60_000
      assert [{{:timeout, :shot}, 5_000, {:crank_effect, ^id, :fired}}] = actions
    end

    test "same name with a new effect id replaces the prior named timer" do
      old_want = {:after, :t, 60_000, :a}
      new_want = {:after, :t, 10_000, :b}
      old_id = Journal.effect_id(:m, 1, old_want)
      new_id = Journal.effect_id(:m, 2, new_want)

      restored = %{
        old_id => %{id: old_id, want: old_want, deadline: 60_000, event: :a, kind: {:named, :t}}
      }

      {actions, pending} =
        Effects.plan_resume(restored, [new_want], ctx(visit_seq: 2, clock: {Fixed, 0}))

      assert Map.has_key?(pending, new_id)
      refute Map.has_key?(pending, old_id)
      assert [{{:timeout, :t}, 10_000, {:crank_effect, ^new_id, :b}}] = actions
    end

    test "restored pending not in current wants still re-arms" do
      want = {:after, 60_000, :timeout}
      id = Journal.effect_id(:m, 1, want)

      restored = %{
        id => %{id: id, want: want, deadline: 60_000, event: :timeout, kind: :state}
      }

      {actions, pending} =
        Effects.plan_resume(restored, [], ctx(visit_seq: 1, clock: {Fixed, 55_000}))

      assert pending[id].deadline == 60_000
      assert [{:state_timeout, 5_000, {:crank_effect, ^id, :timeout}}] = actions
    end

    test "no journal uses the restored deadline, not a fresh full duration" do
      want = {:after, 60_000, :timeout}
      id = Journal.effect_id(:m, 1, want)

      restored = %{
        id => %{id: id, want: want, deadline: 60_000, event: :timeout, kind: :state}
      }

      {actions, pending} =
        Effects.plan_resume(
          restored,
          [want],
          ctx(journal: nil, visit_seq: 1, clock: {Fixed, 55_000})
        )

      assert pending[id].deadline == 60_000

      timeout_actions =
        Enum.filter(actions, fn
          {:state_timeout, _, _} -> true
          {{:timeout, _}, _, _} -> true
          _ -> false
        end)

      assert length(timeout_actions) == 1
      assert {:state_timeout, 5_000, _} = hd(timeout_actions)
    end
  end
end
