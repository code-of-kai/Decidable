defmodule Crank.JournalTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Journal.ETS

  describe "effect identity" do
    test "same want at the same visit is the same id" do
      want = {:send, :dest, :hello}
      assert Journal.effect_id(:m1, 3, want) == Journal.effect_id(:m1, 3, want)
    end

    test "the same want at a later visit is a different id" do
      want = {:send, :dest, :hello}
      refute Journal.effect_id(:m1, 3, want) == Journal.effect_id(:m1, 4, want)
    end

    test "two different wants at the same visit are different ids" do
      refute Journal.effect_id(:m1, 1, {:send, :a, :x}) ==
               Journal.effect_id(:m1, 1, {:send, :a, :y})
    end

    test "digest is stable across processes (term_to_binary deterministic)" do
      want = {:after, 60_000, :timeout_refund}
      a = Journal.digest(want)
      b = Journal.digest(want)
      assert a == b
      assert is_binary(a)
    end
  end

  describe "assert_unique_wants!/1" do
    test "accepts a list of distinct wants" do
      assert :ok ==
               Journal.assert_unique_wants!([
                 {:after, 1_000, :a},
                 {:send, :dest, :b}
               ])
    end

    test "raises when a visit declares two identical wants" do
      wants = [{:send, :dest, :x}, {:send, :dest, :x}]

      assert_raise ArgumentError, ~r/duplicate wants/, fn ->
        Journal.assert_unique_wants!(wants)
      end
    end
  end

  describe "ETS reference implementation" do
    test "record_fired/2 then fired?/2" do
      journal = ETS.new()
      id = Journal.effect_id(:vm, 1, {:send, :x, :y})
      refute Journal.fired?(journal, id)
      assert :ok == Journal.record_fired(journal, id)
      assert Journal.fired?(journal, id)
    end

    test "nil journal never reports fired and record is a no-op" do
      id = Journal.effect_id(:vm, 0, {:next, :go})
      refute Journal.fired?(nil, id)
      assert :ok == Journal.record_fired(nil, id)
      refute Journal.fired?(nil, id)
    end

    test "put_deadline/3 and get_deadline/2" do
      journal = ETS.new()
      id = Journal.effect_id(:vm, 2, {:after, 60_000, :timeout})
      assert :error == Journal.get_deadline(journal, id)
      assert :ok == Journal.put_deadline(journal, id, 12_345)
      assert {:ok, 12_345} == Journal.get_deadline(journal, id)
    end

    test "delete_deadline/2 drops a stored deadline" do
      journal = ETS.new()
      id = Journal.effect_id(:vm, 2, {:after, 60_000, :timeout})
      assert :ok == Journal.put_deadline(journal, id, 12_345)
      assert :ok == Journal.delete_deadline(journal, id)
      assert :error == Journal.get_deadline(journal, id)
    end

    test "prune_through/3 drops visits strictly before the snapshot visit" do
      journal = ETS.new()
      old = Journal.effect_id(:vm, 0, {:send, :a, :b})
      current = Journal.effect_id(:vm, 1, {:send, :a, :b})
      later = Journal.effect_id(:vm, 3, {:send, :a, :b})
      Journal.record_fired(journal, old)
      Journal.record_fired(journal, current)
      Journal.record_fired(journal, later)
      Journal.put_deadline(journal, old, 1)
      Journal.put_deadline(journal, current, 2)

      Journal.prune_through(journal, :vm, 1)

      refute Journal.fired?(journal, old)
      assert Journal.fired?(journal, current)
      assert Journal.fired?(journal, later)
      assert :error == Journal.get_deadline(journal, old)
      assert {:ok, 2} == Journal.get_deadline(journal, current)
    end

    test "survives a Server-shaped public table: two processes share it" do
      journal = ETS.new()
      id = Journal.effect_id(:shared, 0, {:send, self(), :hi})
      parent = self()

      spawn(fn ->
        Journal.record_fired(journal, id)
        send(parent, :recorded)
      end)

      assert_receive :recorded, 500
      assert Journal.fired?(journal, id)
    end
  end
end
