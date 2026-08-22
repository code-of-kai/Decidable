defmodule Crank.Recovery.StoreTest do
  @moduledoc """
  Conformance for `Store.commit(store, id, expected, snapshot, next_pending)`.

  Intents are exactly `%{id, want, due_at, delivery}`. Ids are minted with
  `Journal.effect_id(machine_id, visit, want)`. `next_pending` is the whole
  ordered live set, not a delta. Completing or canceling an id is omitting
  it from that list. Duplicate ids are `===`. Invalid rows do not write
  and do not call the backend.
  """

  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS

  defmodule Probe do
    defstruct [:from]

    def commit(%{from: from}, _id, _expected, _snapshot, _pending) do
      send(from, :backend_commit)
      {:ok, 1}
    end

    def load(%{from: from}, _id) do
      send(from, :backend_load)
      :not_found
    end
  end

  defp snap(visit, opts \\ []) do
    %{
      module: Crank.Examples.Door,
      state: Keyword.get(opts, :state, :locked),
      memory: Keyword.get(opts, :memory, %{}),
      visit_seq: visit,
      engine: Keyword.get(opts, :engine, :running)
    }
  end

  defp intent(visit, want, opts \\ []) do
    machine_id = Keyword.get(opts, :machine_id, :door)

    %{
      id: Journal.effect_id(machine_id, visit, want),
      want: want,
      due_at: Keyword.get(opts, :due_at, default_due_at(want)),
      delivery: Keyword.get(opts, :delivery, default_delivery(want))
    }
  end

  defp default_due_at({:after, _, _}), do: 0
  defp default_due_at({:after, _, _, _}), do: 0
  defp default_due_at(_), do: nil

  defp default_delivery({:after, _, _}), do: :on_transition
  defp default_delivery({:after, _, _, _}), do: :on_transition
  defp default_delivery({:next, _}), do: :on_transition
  defp default_delivery(_), do: :at_least_once

  defp refute_write(store, id, expected, snapshot, pending) do
    before = Store.load(store, id)

    assert {:error, reason} = Store.commit(store, id, expected, snapshot, pending)

    assert tagged_row_error?(reason)
    refute reason in [:conflict, :no_store]
    assert Store.load(store, id) == before
    reason
  end

  defp tagged_row_error?({:invalid_pending, _}), do: true
  defp tagged_row_error?({:invalid_snapshot, _}), do: true
  defp tagged_row_error?({:invalid_id, _}), do: true
  defp tagged_row_error?({:invalid_version, _}), do: true
  defp tagged_row_error?({:runtime_handle, _, _}), do: true
  defp tagged_row_error?({:improper_list, _, _}), do: true
  defp tagged_row_error?(_), do: false

  defp plant(%ETS{table: table}, id, version, snapshot, pending) do
    true = :ets.insert(table, {id, version, snapshot, pending})
    :ok
  end

  defp assert_shared_error(machine_id, snapshot, pending) do
    assert {:error, reason} = Store.validate(machine_id, snapshot, pending)
    store = ETS.new()
    assert {:error, ^reason} = Store.commit(store, machine_id, 0, snapshot, pending)
    assert :not_found == Store.load(store, machine_id)
    plant(store, machine_id, 1, snapshot, pending)
    assert {:error, ^reason} = Store.load(store, machine_id)
    reason
  end

  describe "create []" do
    test "first commit at expected 0 creates version 1 with empty pending" do
      store = ETS.new()
      snapshot = snap(0)
      assert :not_found == Store.load(store, :door)

      assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, [])
      assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
    end

    test "nil store is :no_store, not :not_found" do
      assert {:error, :no_store} == Store.load(nil, :door)
      assert {:error, :no_store} == Store.commit(nil, :door, 0, snap(0), [])
      assert {:error, :no_store} == Store.commit(nil, :door, 0, snap(0), :not_a_list)
    end
  end

  describe "replace full list" do
    test "omitting an id replaces the live set" do
      store = ETS.new()
      keep = intent(1, {:send, :x, :y})
      drop = intent(1, {:send, :z, :w})

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [keep, drop])
      assert {:ok, 1, _, [^keep, ^drop]} = Store.load(store, :door)

      assert {:ok, 2} == Store.commit(store, :door, 1, snap(1), [keep])
      assert {:ok, 2, _, [^keep]} = Store.load(store, :door)

      assert {:ok, 3} == Store.commit(store, :door, 2, snap(2), [])
      assert {:ok, 3, _, []} = Store.load(store, :door)
    end

    test "replacing with a disjoint id list does not require a complete of the old ids" do
      store = ETS.new()
      old = intent(1, {:send, :old, 1})
      new = intent(2, {:send, :new, 1})

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [old])
      assert {:ok, 2} == Store.commit(store, :door, 1, snap(2), [new])
      assert {:ok, 2, stored, [^new]} = Store.load(store, :door)
      assert stored == snap(2)
    end

    test "the same live id may appear again on a later commit" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [live])
      assert {:ok, 2} == Store.commit(store, :door, 1, snap(2), [live])
      assert {:ok, 2, stored, [^live]} = Store.load(store, :door)
      assert stored == snap(2)
    end
  end

  describe "CAS conflict" do
    test "stale expected_version conflicts and does not clobber snapshot or pending" do
      store = ETS.new()
      first = snap(0)
      second = snap(1, state: :unlocked)
      live = intent(0, {:send, :x, :y})

      assert {:ok, 1} == Store.commit(store, :door, 0, first, [live])
      assert {:error, :conflict} == Store.commit(store, :door, 0, second, [])
      assert {:ok, 1, ^first, [^live]} = Store.load(store, :door)
    end

    test "two machine ids do not share versions or intents" do
      store = ETS.new()
      a = snap(0)
      b = snap(0, state: :unlocked)
      pending_a = [intent(0, {:send, :a, 1}, machine_id: :a)]
      pending_b = [intent(0, {:send, :b, 1}, machine_id: :b)]

      assert {:ok, 1} == Store.commit(store, :a, 0, a, pending_a)
      assert {:ok, 1} == Store.commit(store, :b, 0, b, pending_b)
      assert {:ok, 1, ^a, ^pending_a} = Store.load(store, :a)
      assert {:ok, 1, ^b, ^pending_b} = Store.load(store, :b)
    end
  end

  describe "canonical ids" do
    test "helpers mint {machine_id, visit, Journal.digest(want)}" do
      want = {:send, :x, :y}
      pending = intent(1, want)
      assert pending.id === Journal.effect_id(:door, 1, want)
      assert pending.id === {:door, 1, Journal.digest(want)}
    end

    test "raw intent ids are rejected and do not write" do
      store = ETS.new()
      want = {:send, :x, :y}
      snapshot = snap(1)

      for id <- [1, 1.0, :live, :old, :new] do
        bad = %{id: id, want: want, due_at: nil, delivery: :at_least_once}
        assert {:invalid_id, ^bad} = refute_write(store, :door, 0, snapshot, [bad])
      end
    end

    test "intent machine 1.0 is not accepted on machine 1" do
      store = ETS.new()
      want = {:send, :x, :y}
      bad = intent(0, want, machine_id: 1.0)
      refute bad.id === Journal.effect_id(1, 0, want)
      assert {:invalid_id, ^bad} = refute_write(store, 1, 0, snap(0), [bad])
    end

    test "visit greater than snapshot.visit_seq is rejected" do
      store = ETS.new()
      bad = intent(2, {:send, :x, :y})
      assert {:invalid_id, ^bad} = refute_write(store, :door, 0, snap(1), [bad])
    end

    test "digest mismatch is rejected" do
      store = ETS.new()
      want = {:send, :x, :y}
      id = Journal.effect_id(:door, 1, want)

      bad = %{
        id: id,
        want: {:send, :z, :w},
        due_at: nil,
        delivery: :at_least_once
      }

      assert {:invalid_id, ^bad} = refute_write(store, :door, 0, snap(1), [bad])
    end

    test "carried visit 0 on a later snapshot is accepted" do
      store = ETS.new()
      live = intent(0, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(0), [live])
      assert {:ok, 2} == Store.commit(store, :door, 1, snap(5), [live])
      assert {:ok, 2, stored, [^live]} = Store.load(store, :door)
      assert stored.visit_seq == 5
    end
  end

  describe "=== uniqueness" do
    test "duplicate canonical id by === is rejected and does not write" do
      store = ETS.new()
      a = intent(1, {:send, :x, :y})
      b = %{a | delivery: :at_most_once}
      id = a.id
      reason = refute_write(store, :door, 0, snap(1), [a, b])
      assert {:invalid_pending, {:duplicate, ^id}} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "two copies of the same live intent are duplicate under ===" do
      store = ETS.new()
      a = intent(1, {:send, :x, :y})
      id = a.id
      reason = refute_write(store, :door, 0, snap(1), [a, a])
      assert {:invalid_pending, {:duplicate, ^id}} = reason
    end
  end

  describe "timer targets unique by ===" do
    test "timer names 1 and 1.0 coexist because uniqueness is ===" do
      store = ETS.new()
      one = intent(1, {:after, 1, 10, :a}, due_at: 1)
      one_dot = intent(1, {:after, 1.0, 20, :b}, due_at: 2)
      assert one.want != one_dot.want
      refute timeout_name(one.want) === timeout_name(one_dot.want)

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [one, one_dot])
      assert {:ok, 1, _, loaded} = Store.load(store, :door)
      assert loaded === [one, one_dot]
    end

    test "two anonymous afters are rejected and do not write" do
      store = ETS.new()
      a = intent(1, {:after, 10, :a}, due_at: 1)
      b = intent(1, {:after, 20, :b}, due_at: 2)
      reason = refute_write(store, :door, 0, snap(1), [a, b])
      assert {:invalid_pending, {:duplicate_timer, :anonymous}} = reason
    end

    test "two named afters with the same === name are rejected" do
      store = ETS.new()
      a = intent(1, {:after, 1, 10, :a}, due_at: 1)
      b = intent(1, {:after, 1, 20, :b}, due_at: 2)
      refute a.id === b.id
      reason = refute_write(store, :door, 0, snap(1), [a, b])
      assert {:invalid_pending, {:duplicate_timer, 1}} = reason
    end

    test "one anonymous and one named timer may both live" do
      store = ETS.new()
      anon = intent(1, {:after, 10, :tick}, due_at: 1)
      named = intent(1, {:after, :shot, 20, :fired}, due_at: 2)
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [anon, named])
      assert {:ok, 1, _, [^anon, ^named]} = Store.load(store, :door)
    end
  end

  describe "{:cancel, _} rejected" do
    test "{:cancel, name} is not a stored want" do
      store = ETS.new()
      bad = intent(0, {:cancel, :shot})
      reason = refute_write(store, :door, 0, snap(0), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
      assert :not_found == Store.load(store, :door)
    end
  end

  describe "due_at by want class" do
    test "{:after, ms, event} with integer due_at commits" do
      store = ETS.new()
      pending = intent(1, {:after, 1_000, :t}, due_at: 5_000)
      assert pending.delivery == :on_transition
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [pending])
      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)
    end

    test "{:after, name, ms, event} with integer due_at commits" do
      store = ETS.new()
      pending = intent(1, {:after, :shot, 60_000, :fired}, due_at: 70_000)
      assert pending.delivery == :on_transition
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [pending])
      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)
    end

    test "{:send, dest, msg} with due_at nil commits" do
      store = ETS.new()
      pending = intent(1, {:send, :x, :y}, due_at: nil)
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [pending])
      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)
    end

    test "{:telemetry, name, measurements, metadata} with due_at nil commits" do
      store = ETS.new()
      want = {:telemetry, [:crank, :store, :schema], %{count: 1}, %{}}
      pending = intent(1, want, due_at: nil)
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [pending])
      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)
    end

    test "{:next, event} with due_at nil commits" do
      store = ETS.new()
      pending = intent(1, {:next, :advance}, due_at: nil)
      assert pending.delivery == :on_transition
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [pending])
      assert {:ok, 1, _, [^pending]} = Store.load(store, :door)
    end

    test "{:after, ms, event} with due_at nil is rejected and does not write" do
      store = ETS.new()
      pending = intent(1, {:after, 1_000, :t}, due_at: nil)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end

    test "{:after, name, ms, event} with due_at nil is rejected and does not write" do
      store = ETS.new()
      pending = intent(1, {:after, :shot, 60_000, :fired}, due_at: nil)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end

    test "{:send, dest, msg} with integer due_at is rejected and does not write" do
      store = ETS.new()
      pending = intent(1, {:send, :x, :y}, due_at: 70_000)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end

    test "{:telemetry, ...} with integer due_at is rejected and does not write" do
      store = ETS.new()
      want = {:telemetry, [:crank, :store, :schema], %{count: 1}, %{}}
      pending = intent(1, want, due_at: 70_000)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end

    test "{:next, event} with integer due_at is rejected and does not write" do
      store = ETS.new()
      pending = intent(1, {:next, :advance}, due_at: 70_000)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end

    test "timeout due_at must be an integer, not a float" do
      store = ETS.new()
      pending = intent(1, {:after, 1_000, :t}, due_at: 5_000.0)
      reason = refute_write(store, :door, 0, snap(1), [pending])
      assert {:invalid_pending, {:malformed, ^pending}} = reason
    end
  end

  describe "delivery required" do
    test "missing delivery is malformed and does not write" do
      store = ETS.new()
      bad = Map.delete(intent(1, {:send, :x, :y}), :delivery)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "send at-least-once and at-most-once both round-trip" do
      store = ETS.new()
      alo = intent(1, {:send, :x, :y}, delivery: :at_least_once)
      amo = intent(1, {:send, :z, :w}, delivery: :at_most_once)

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [alo, amo])
      assert {:ok, 1, _, [^alo, ^amo]} = Store.load(store, :door)
      assert alo.delivery == :at_least_once
      assert amo.delivery == :at_most_once
    end

    test "telemetry at-least-once and at-most-once both round-trip" do
      store = ETS.new()
      alo_want = {:telemetry, [:crank, :store, :alo], %{}, %{}}
      amo_want = {:telemetry, [:crank, :store, :amo], %{}, %{}}
      alo = intent(1, alo_want, delivery: :at_least_once)
      amo = intent(1, amo_want, delivery: :at_most_once)

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [alo, amo])
      assert {:ok, 1, _, [^alo, ^amo]} = Store.load(store, :door)
    end

    test "after and next require :on_transition" do
      store = ETS.new()
      after_i = intent(1, {:after, 10, :e}, due_at: 10)
      named = intent(1, {:after, :shot, 10, :e}, due_at: 10)
      next_i = intent(1, {:next, :go})

      assert after_i.delivery == :on_transition
      assert named.delivery == :on_transition
      assert next_i.delivery == :on_transition
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [after_i, named, next_i])
      assert {:ok, 1, _, [^after_i, ^named, ^next_i]} = Store.load(store, :door)
    end

    test "send with :on_transition is malformed" do
      store = ETS.new()
      bad = intent(1, {:send, :x, :y}, delivery: :on_transition)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
    end

    test "telemetry with :on_transition is malformed" do
      store = ETS.new()
      want = {:telemetry, [:crank, :store, :delivery], %{}, %{}}
      bad = intent(1, want, delivery: :on_transition)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
    end

    test "after with :at_least_once or :at_most_once is malformed" do
      store = ETS.new()
      alo = intent(1, {:after, 10, :e}, delivery: :at_least_once)
      amo = intent(1, {:after, :shot, 10, :e}, delivery: :at_most_once)

      assert {:invalid_pending, {:malformed, ^alo}} =
               refute_write(store, :door, 0, snap(1), [alo])

      assert {:invalid_pending, {:malformed, ^amo}} =
               refute_write(store, :door, 0, snap(1), [amo])
    end

    test "next with :at_least_once is malformed" do
      store = ETS.new()
      bad = intent(1, {:next, :go}, delivery: :at_least_once)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
    end

    test "unknown delivery atom is malformed" do
      store = ETS.new()
      bad = intent(1, {:send, :x, :y}, delivery: :banana)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
    end

    test "status on an intent is malformed" do
      store = ETS.new()
      bad = Map.put(intent(1, {:send, :x, :y}), :status, :pending)
      reason = refute_write(store, :door, 0, snap(1), [bad])
      assert {:invalid_pending, {:malformed, ^bad}} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "an intent missing id, want, due_at, or delivery is malformed" do
      store = ETS.new()
      valid = intent(1, {:send, :x, :y})

      for key <- [:id, :want, :due_at, :delivery] do
        bad = Map.delete(valid, key)
        reason = refute_write(store, :door, 0, snap(1), [bad])
        assert {:invalid_pending, {:malformed, ^bad}} = reason
        assert :not_found == Store.load(store, :door)
      end
    end

    test "a delta map is not next_pending" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})

      for pending <- [:nope, %{}, %{enqueue: [live]}, %{enqueue: [], complete: []}, nil] do
        reason = refute_write(store, :door, 0, snap(0), pending)
        assert {:invalid_pending, {:malformed, ^pending}} = reason
        assert :not_found == Store.load(store, :door)
      end
    end

    test "a delta map does not clobber an existing row" do
      store = ETS.new()
      live = intent(1, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [live])

      reason = refute_write(store, :door, 1, snap(2), %{enqueue: []})
      assert {:invalid_pending, {:malformed, %{enqueue: []}}} = reason
      assert {:ok, 1, stored, [^live]} = Store.load(store, :door)
      assert stored == snap(1)
    end
  end

  describe "send dest and telemetry name" do
    test "atom and {atom, node} dests commit; pid dests are not durable" do
      store = ETS.new()
      atom_i = intent(1, {:send, :mailbox, :y})
      pair_i = intent(1, {:send, {:mailbox, node()}, :y})
      pid_i = intent(1, {:send, self(), :y})

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [atom_i, pair_i])
      assert {:ok, 1, _, [^atom_i, ^pair_i]} = Store.load(store, :door)

      assert {:invalid_pending, {:malformed, ^pid_i}} =
               refute_write(store, :door, 1, snap(1), [pid_i])
    end

    test "invalid send dest is malformed and does not write" do
      store = ETS.new()

      for dest <- [self(), "name", 123, {1, node()}, {:mailbox, "node"}, {:via, :mod, :x}] do
        bad = intent(1, {:send, dest, :y})
        reason = refute_write(store, :door, 0, snap(1), [bad])
        assert {:invalid_pending, {:malformed, ^bad}} = reason
      end
    end

    test "telemetry name must be a nonempty proper list of atoms" do
      store = ETS.new()
      good = intent(1, {:telemetry, [:crank, :user, :event], %{}, %{}})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [good])

      for name <- [[], [:crank | :event], ["crank"], [:crank, "event"], "crank", [:crank, 1]] do
        bad = intent(1, {:telemetry, name, %{}, %{}})
        reason = refute_write(store, :door, 0, snap(1), [bad])
        assert {:invalid_pending, {:malformed, ^bad}} = reason
      end

      assert {:ok, 1, _, [^good]} = Store.load(store, :door)
    end
  end

  describe "off snapshot pending" do
    test "off snapshot may keep immediate send and user telemetry" do
      store = ETS.new()
      off = snap(1, engine: {:off, :done})
      send_i = intent(1, {:send, :x, :y})
      telem = intent(1, {:telemetry, [:door, :stopped], %{}, %{}})

      assert {:ok, 1} == Store.commit(store, :door, 0, off, [send_i, telem])
      assert {:ok, 1, ^off, [^send_i, ^telem]} = Store.load(store, :door)
    end

    test "off snapshot rejects timer and {:next, _}" do
      store = ETS.new()
      off = snap(1, engine: {:off, :done})
      after_i = intent(1, {:after, 10, :t}, due_at: 1)
      named = intent(1, {:after, :shot, 10, :t}, due_at: 1)
      next_i = intent(1, {:next, :go})

      assert {:invalid_pending, {:malformed, ^after_i}} =
               refute_write(store, :door, 0, off, [after_i])

      assert {:invalid_pending, {:malformed, ^named}} =
               refute_write(store, :door, 0, off, [named])

      assert {:invalid_pending, {:malformed, ^next_i}} =
               refute_write(store, :door, 0, off, [next_i])
    end
  end

  describe "engine shape" do
    test "engine :bogus is invalid and does not write" do
      store = ETS.new()
      bad = snap(0, engine: :bogus)
      reason = refute_write(store, :door, 0, bad, [])
      assert {:invalid_snapshot, ^bad} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "engine {:off, reason} with empty pending commits" do
      store = ETS.new()
      off = snap(0, engine: {:off, :halt})
      assert {:ok, 1} == Store.commit(store, :door, 0, off, [])
      assert {:ok, 1, ^off, []} = Store.load(store, :door)
    end
  end

  describe "validate/3 shared by commit and load" do
    test "raw id 1 is the same error on validate, commit, and load" do
      snapshot = snap(1)
      bad = %{id: 1, want: {:send, :x, :y}, due_at: nil, delivery: :at_least_once}
      assert {:invalid_id, ^bad} = assert_shared_error(:door, snapshot, [bad])
    end

    test "malformed pending is the same error on validate, commit, and load" do
      snapshot = snap(0)

      assert {:invalid_pending, {:malformed, :nope}} =
               assert_shared_error(:door, snapshot, :nope)
    end

    test "engine :bogus is the same error on validate, commit, and load" do
      bad = snap(0, engine: :bogus)
      assert {:invalid_snapshot, ^bad} = assert_shared_error(:door, bad, [])
    end

    test "module \"not-an-atom\" is the same error on validate, commit, and planted load" do
      bad = %{module: "not-an-atom", state: :s, memory: %{}, visit_seq: 0, engine: :running}
      assert {:invalid_snapshot, ^bad} = assert_shared_error(:door, bad, [])
    end

    test "Store has no public apply_delta" do
      refute function_exported?(Store, :apply_delta, 2)
    end
  end

  describe "invalid never calls the backend" do
    test "invalid pending does not call backend commit" do
      store = %Probe{from: self()}
      bad = %{id: 1, want: {:send, :x, :y}, due_at: nil, delivery: :at_least_once}
      assert {:error, {:invalid_id, ^bad}} = Store.commit(store, :door, 0, snap(1), [bad])
      refute_received :backend_commit
    end

    test "engine :bogus does not call backend commit" do
      store = %Probe{from: self()}
      bad = snap(0, engine: :bogus)
      assert {:error, {:invalid_snapshot, ^bad}} = Store.commit(store, :door, 0, bad, [])
      refute_received :backend_commit
    end

    test "delta map does not call backend commit" do
      store = %Probe{from: self()}

      assert {:error, {:invalid_pending, {:malformed, %{enqueue: []}}}} =
               Store.commit(store, :door, 0, snap(0), %{enqueue: []})

      refute_received :backend_commit
    end

    test "non-atom module does not call backend commit" do
      store = %Probe{from: self()}
      bad = %{module: "not-an-atom", state: :s, memory: %{}, visit_seq: 0, engine: :running}
      assert {:error, {:invalid_snapshot, ^bad}} = Store.commit(store, :door, 0, bad, [])
      refute_received :backend_commit
    end

    test "invalid expected_version does not call backend commit" do
      store = %Probe{from: self()}
      assert {:error, {:invalid_version, 1.0}} = Store.commit(store, :door, 1.0, snap(0), [])
      refute_received :backend_commit
    end

    test "%Crank{} extra keys do not call backend commit" do
      store = %Probe{from: self()}
      machine = Crank.new(Crank.Examples.Door)
      assert {:error, {:invalid_snapshot, ^machine}} = Store.commit(store, :door, 0, machine, [])
      refute_received :backend_commit
    end

    test "empty telemetry name does not call backend commit" do
      store = %Probe{from: self()}
      bad = intent(1, {:telemetry, [], %{}, %{}})

      assert {:error, {:invalid_pending, {:malformed, ^bad}}} =
               Store.commit(store, :door, 0, snap(1), [bad])

      refute_received :backend_commit
    end
  end

  describe "corrupt load fail-closed" do
    test "planted pending missing delivery is not returned as ok" do
      store = ETS.new()
      snapshot = snap(1)
      live = intent(1, {:send, :x, :y})
      corrupt = [Map.delete(live, :delivery)]
      plant(store, :door, 1, snapshot, corrupt)

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
      refute match?({:ok, _, _, _}, Store.load(store, :door))
    end

    test "planted {:cancel, _} pending is not returned as ok" do
      store = ETS.new()
      snapshot = snap(0)
      corrupt = [intent(0, {:cancel, :shot})]
      plant(store, :door, 1, snapshot, corrupt)

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
    end

    test "planted non-list pending is not returned as ok" do
      store = ETS.new()
      snapshot = snap(0)
      plant(store, :door, 1, snapshot, :nope)

      assert {:error, {:invalid_pending, {:malformed, :nope}}} = Store.load(store, :door)
    end

    test "planted duplicate canonical ids are not returned as ok" do
      store = ETS.new()
      snapshot = snap(1)
      a = intent(1, {:send, :x, :y})
      b = %{a | delivery: :at_most_once}
      plant(store, :door, 1, snapshot, [a, b])
      id = a.id

      assert {:error, {:invalid_pending, {:duplicate, ^id}}} = Store.load(store, :door)
    end

    test "planted raw ids 1 and 1.0 fail closed" do
      store = ETS.new()
      snapshot = snap(0)
      one = %{id: 1, want: {:send, :x, :y}, due_at: nil, delivery: :at_least_once}
      one_dot = %{id: 1.0, want: {:send, :z, :y}, due_at: nil, delivery: :at_most_once}
      plant(store, :door, 1, snapshot, [one, one_dot])

      assert {:error, {:invalid_id, _}} = Store.load(store, :door)
      refute match?({:ok, _, _, _}, Store.load(store, :door))
    end

    test "planted extra keys on an intent fail closed" do
      store = ETS.new()
      snapshot = snap(1)
      corrupt = [Map.put(intent(1, {:send, :x, :y}), :status, :pending)]
      plant(store, :door, 1, snapshot, corrupt)

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
    end

    test "planted extra snapshot keys fail closed" do
      store = ETS.new()
      dirty = Map.put(snap(0), :noise, :drop_me)
      plant(store, :door, 1, dirty, [])

      assert {:error, {:invalid_snapshot, ^dirty}} = Store.load(store, :door)
    end

    test "planted snapshot missing visit_seq fails closed without raising" do
      store = ETS.new()
      bad = Map.delete(snap(0), :visit_seq)
      plant(store, :door, 1, bad, [])

      assert {:error, {:invalid_snapshot, ^bad}} = Store.load(store, :door)
    end

    test "planted engine :bogus fails closed" do
      store = ETS.new()
      bad = snap(0, engine: :bogus)
      plant(store, :door, 1, bad, [])

      assert {:error, {:invalid_snapshot, ^bad}} = Store.load(store, :door)
    end

    test "planted version 0 fails closed" do
      store = ETS.new()
      plant(store, :door, 0, snap(0), [])

      assert {:error, {:invalid_version, 0}} = Store.load(store, :door)
    end

    test "planted version 1.0 fails closed" do
      store = ETS.new()
      plant(store, :door, 1.0, snap(0), [])

      assert {:error, {:invalid_version, 1.0}} = Store.load(store, :door)
    end

    test "planted empty telemetry name fails closed" do
      store = ETS.new()
      snapshot = snap(1)
      corrupt = [intent(1, {:telemetry, [], %{}, %{}})]
      plant(store, :door, 1, snapshot, corrupt)

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
      refute match?({:ok, _, _, _}, Store.load(store, :door))
    end

    test "planted timer on an off snapshot fails closed" do
      store = ETS.new()
      off = snap(1, engine: {:off, :done})
      corrupt = [intent(1, {:after, 10, :t}, due_at: 1)]
      plant(store, :door, 1, off, corrupt)

      assert {:error, {:invalid_pending, {:malformed, _}}} = Store.load(store, :door)
    end

    test "planted two anonymous afters fail closed" do
      store = ETS.new()
      snapshot = snap(1)
      a = intent(1, {:after, 10, :a}, due_at: 1)
      b = intent(1, {:after, 20, :b}, due_at: 2)
      plant(store, :door, 1, snapshot, [a, b])

      assert {:error, {:invalid_pending, {:duplicate_timer, :anonymous}}} =
               Store.load(store, :door)
    end

    test "planted too-short row is invalid_row and does not raise" do
      store = ETS.new()
      row = {:door, 1, snap(0)}
      true = :ets.insert(store.table, row)

      assert {:error, {:invalid_row, ^row}} = ETS.load(store, :door)
      assert {:error, {:invalid_row, ^row}} = Store.load(store, :door)
      refute match?({:ok, _, _, _}, Store.load(store, :door))
    end

    test "planted too-long row is invalid_row and does not raise" do
      store = ETS.new()
      row = {:door, 1, snap(0), [], :extra}
      true = :ets.insert(store.table, row)

      assert {:error, {:invalid_row, ^row}} = ETS.load(store, :door)
      assert {:error, {:invalid_row, ^row}} = Store.load(store, :door)
      refute match?({:ok, _, _, _}, Store.load(store, :door))
    end
  end

  describe "1 vs 1.0 machine ids isolated" do
    test "machine ids 1 and 1.0 are isolated on one table" do
      store = ETS.new()
      a = snap(0, memory: %{k: :a})
      b = snap(0, memory: %{k: :b})
      pending_a = [intent(0, {:send, :a, 1}, machine_id: 1)]
      pending_b = [intent(0, {:send, :b, 1}, machine_id: 1.0)]

      assert {:ok, 1} == Store.commit(store, 1, 0, a, pending_a)
      assert {:ok, 1} == Store.commit(store, 1.0, 0, b, pending_b)
      assert {:ok, 1, ^a, ^pending_a} = Store.load(store, 1)
      assert {:ok, 1, ^b, ^pending_b} = Store.load(store, 1.0)

      a2 = snap(1, memory: %{k: :a2})
      assert {:ok, 2} == Store.commit(store, 1, 1, a2, pending_a)
      assert {:ok, 2, ^a2, ^pending_a} = Store.load(store, 1)
      assert {:ok, 1, ^b, ^pending_b} = Store.load(store, 1.0)
    end
  end

  describe "concurrency create/update" do
    test "concurrent first commits: exactly one winner, rest conflict" do
      store = ETS.new()
      n = 128

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            Store.commit(store, :door, 0, snap(0, memory: %{who: i}), [])
          end,
          max_concurrency: n,
          timeout: 5_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:ok, 1})) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == n - 1
      assert {:ok, 1, winner, []} = Store.load(store, :door)
      assert winner.memory.who in 1..n
    end

    test "concurrent updates at the same expected version: exactly one winner" do
      store = ETS.new()
      live = intent(0, {:send, :x, :y})
      assert {:ok, 1} == Store.commit(store, :door, 0, snap(0), [live])
      n = 64

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            next = intent(1, {:send, :mailbox, i})

            Store.commit(
              store,
              :door,
              1,
              snap(1, memory: %{who: i}),
              [next]
            )
          end,
          max_concurrency: n,
          timeout: 5_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:ok, 2})) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == n - 1
      assert {:ok, 2, winner, [pending]} = Store.load(store, :door)
      assert winner.memory.who in 1..n
      assert winner.visit_seq == 1
      assert {:send, :mailbox, who} = pending.want
      assert who == winner.memory.who
      assert pending.id === Journal.effect_id(:door, 1, pending.want)
      assert pending.delivery == :at_least_once
    end
  end

  describe ":_ and :\"$1\" keys" do
    test "CAS update works when the machine id is :_ or :\"$1\"" do
      Enum.each([:_, :"$1"], fn id ->
        store = ETS.new()
        first = snap(0)
        second = snap(1, state: :unlocked)
        live = [intent(1, {:send, :x, :y}, machine_id: id)]

        assert {:ok, 1} == Store.commit(store, id, 0, first, [])
        assert {:ok, 2} == Store.commit(store, id, 1, second, live)
        assert {:error, :conflict} == Store.commit(store, id, 1, first, [])
        assert {:ok, 2, ^second, ^live} = Store.load(store, id)
      end)
    end
  end

  describe "order preserved" do
    test "next_pending order is stored as given, not id order" do
      store = ETS.new()
      first = intent(1, {:send, :a, 1})
      second = intent(1, {:send, :b, 1})
      third = intent(1, {:after, 1_000, :t}, due_at: 5_000)

      assert {:ok, 1} == Store.commit(store, :door, 0, snap(1), [second, first, third])
      assert {:ok, 1, _, [^second, ^first, ^third]} = Store.load(store, :door)
    end
  end

  describe "exact snapshot keys" do
    test "snapshot missing visit_seq is tagged invalid_snapshot and does not write" do
      store = ETS.new()
      bad = Map.delete(snap(0), :visit_seq)
      reason = refute_write(store, :door, 0, bad, [])
      assert {:invalid_snapshot, ^bad} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "Crank.snapshot/1 is the canonical current projection" do
      store = ETS.new()
      machine = Crank.Examples.Door |> Crank.new() |> Crank.turn(:unlock)
      snapshot = Crank.snapshot(machine)
      refute Map.has_key?(snapshot, :pending)

      assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, [])
      assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
    end

    test "commit rejects extra snapshot keys rather than dropping them" do
      store = ETS.new()
      live = intent(0, {:send, :x, :y})

      dirty =
        snap(0)
        |> Map.put(:pending, [live])
        |> Map.put(:noise, :drop_me)

      reason = refute_write(store, :door, 0, dirty, [])
      assert {:invalid_snapshot, ^dirty} = reason
      assert :not_found == Store.load(store, :door)
    end

    test "non-integer expected_version is invalid_version and does not write" do
      store = ETS.new()
      assert {:error, {:invalid_version, 1.0}} = Store.commit(store, :door, 1.0, snap(0), [])
      assert :not_found == Store.load(store, :door)
    end

    test "snapshot module must be an atom" do
      store = ETS.new()
      bad = %{module: "not-an-atom", state: :s, memory: %{}, visit_seq: 0, engine: :running}
      reason = refute_write(store, :door, 0, bad, [])
      assert {:invalid_snapshot, ^bad} = reason

      assert_raise ArgumentError, fn ->
        Store.snapshot!(bad)
      end
    end

    test "%Crank{} is extra keys; Crank.snapshot/1 is the current projection, Crank.Snapshot the codec" do
      store = ETS.new()
      machine = Crank.new(Crank.Examples.Door)
      reason = refute_write(store, :door, 0, machine, [])
      assert {:invalid_snapshot, ^machine} = reason
      snapshot = Crank.snapshot(machine)
      assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, [])
      assert {:ok, 1, ^snapshot, []} = Store.load(store, :door)
    end
  end

  describe "portable recovery row" do
    defmodule BoomOff do
      @moduledoc false
      use Crank
      @impl true
      def start(_), do: raise("start")
      @impl true
      def turn(_event, _state, memory), do: {:stay, memory}
      @impl true
      def wants(_state, _memory), do: raise("wants")
    end

    test "pid in snapshot memory does not call backend and planted load fails closed" do
      pid = self()
      bad = snap(0, memory: %{p: pid})
      store = %Probe{from: self()}

      assert {:error, {:runtime_handle, [:memory, :p], ^pid}} =
               Store.commit(store, :door, 0, bad, [])

      refute_received :backend_commit

      ets = ETS.new()
      plant(ets, :door, 1, bad, [])
      assert {:error, {:runtime_handle, [:memory, :p], ^pid}} = Store.load(ets, :door)
      assert_raise ArgumentError, fn -> Store.snapshot!(bad) end
    end

    test "load of a pid id does not call the backend" do
      pid = self()
      store = %Probe{from: self()}

      assert {:error, {:invalid_id, {:runtime_handle, [:machine_id], ^pid}}} =
               Store.load(store, pid)

      refute_received :backend_load
    end

    test "machine_id pid, send/timer/next/telemetry handles, map keys, and off reason" do
      store = ETS.new()
      snapshot = snap(0)
      pid = self()
      ref = make_ref()
      fun = fn -> :ok end
      port = Port.open({:spawn, "true"}, [])

      try do
        assert {:error, {:invalid_id, {:runtime_handle, [:machine_id], ^pid}}} =
                 Store.commit(store, pid, 0, snapshot, [])

        send_i = intent(0, {:send, :mailbox, pid})

        assert {:error, {:runtime_handle, [:pending, 0, :want, 2], ^pid}} =
                 Store.commit(store, :door, 0, snapshot, [send_i])

        timer = intent(0, {:after, 10, ref}, due_at: 1)

        assert {:error, {:runtime_handle, [:pending, 0, :want, 2], ^ref}} =
                 Store.commit(store, :door, 0, snap(0), [timer])

        nxt = intent(0, {:next, ref})

        assert {:error, {:runtime_handle, [:pending, 0, :want, 1], ^ref}} =
                 Store.commit(store, :door, 0, snap(0), [nxt])

        telem = intent(0, {:telemetry, [:door, :x], %{}, %{k: fun}})

        assert {:error, {:runtime_handle, [:pending, 0, :want, 3, :k], ^fun}} =
                 Store.commit(store, :door, 0, snap(0), [telem])

        keyed = snap(0, memory: %{pid => :v})

        assert {:error, {:runtime_handle, [:memory, {:key, ^pid}], ^pid}} =
                 Store.commit(store, :door, 0, keyed, [])

        off = snap(0, engine: {:off, port})

        assert {:error, {:runtime_handle, [:engine, :off], ^port}} =
                 Store.commit(store, :door, 0, off, [])

        assert :not_found == Store.load(store, :door)
      after
        if Port.info(port), do: Port.close(port)
      end
    end

    test "improper pending is tagged, never FunctionClauseError" do
      live = intent(0, {:send, :x, :y})
      improper = [live | :tail]
      snapshot = snap(0)
      probe = %Probe{from: self()}

      assert {:error, {:improper_list, [:pending, {:tail, 1}], :tail}} =
               Store.validate(:door, snapshot, improper)

      assert {:error, {:improper_list, [:pending, {:tail, 1}], :tail}} =
               Store.commit(probe, :door, 0, snapshot, improper)

      refute_received :backend_commit

      ets = ETS.new()
      plant(ets, :door, 1, snapshot, improper)

      assert {:error, {:improper_list, [:pending, {:tail, 1}], :tail}} =
               Store.load(ets, :door)
    end

    test "invalid snapshot beats invalid pending and does not call backend" do
      bad = snap(0, engine: :bogus)
      probe = %Probe{from: self()}
      live = intent(0, {:send, self(), :y})

      assert {:error, {:invalid_snapshot, ^bad}} = Store.validate(:door, bad, [live])
      assert {:error, {:invalid_snapshot, ^bad}} = Store.commit(probe, :door, 0, bad, [live])
      refute_received :backend_commit
    end

    test "off validation never invokes module callbacks" do
      off = %{
        module: BoomOff,
        state: :idle,
        memory: %{},
        visit_seq: 0,
        engine: {:off, :planned}
      }

      assert {:ok, ^off, []} = Store.validate(:door, off, [])
      store = ETS.new()
      assert {:ok, 1} == Store.commit(store, :door, 0, off, [])
      assert {:ok, 1, ^off, []} = Store.load(store, :door)
    end
  end

  defp timeout_name({:after, name, ms, _event}) when is_integer(ms), do: name
end
