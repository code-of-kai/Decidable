defmodule Crank.Server.EffectsTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Journal.ETS
  alias Crank.Server.Effects

  defp ctx(opts \\ []) do
    %{
      journal: Keyword.get(opts, :journal),
      id: Keyword.get(opts, :id, :m),
      visit_seq: Keyword.get(opts, :visit_seq, 1),
      delivery: Keyword.get(opts, :delivery, :at_least_once),
      clock: Keyword.get(opts, :clock, {Crank.Clock.Native, nil})
    }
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
end
