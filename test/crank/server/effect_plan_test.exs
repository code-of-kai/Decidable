defmodule Crank.Server.EffectPlanTest do
  use ExUnit.Case, async: true

  alias Crank.Journal
  alias Crank.Recovery.Store
  alias Crank.Recovery.Store.ETS
  alias Crank.Server.EffectPlan

  defp snap(visit, opts \\ []) do
    %{
      module: Crank.Examples.Door,
      state: Keyword.get(opts, :state, :locked),
      memory: Keyword.get(opts, :memory, %{}),
      visit_seq: visit,
      engine: Keyword.get(opts, :engine, :running)
    }
  end

  test "plan/2 drops Server pending from the codec snapshot and enqueues intents" do
    store = ETS.new()
    want = {:after, :shot, 60_000, :fired}
    id = Journal.effect_id(:door, 1, want)

    pending = %{
      id => %{id: id, want: want, deadline: 70_000, event: :fired, kind: {:named, :shot}}
    }

    image =
      snap(1, state: :later)
      |> Map.put(:pending, pending)
      |> Map.put(:noise, :drop_me)

    {snapshot, delta} = EffectPlan.plan(image, pending)
    refute Map.has_key?(snapshot, :pending)
    refute Map.has_key?(snapshot, :noise)
    assert snapshot == snap(1, state: :later)

    assert %{enqueue: [intent]} = delta
    assert intent.id == id
    assert intent.want == want
    assert intent.status == :pending
    assert intent.due_at == 70_000

    assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, delta)
    assert {:ok, 1, ^snapshot, [^intent]} = Store.load(store, :door)
  end

  test "plan/2 with empty pending enqueues nothing" do
    {snapshot, delta} = EffectPlan.plan(snap(0), %{})
    assert snapshot == snap(0)
    assert delta == %{enqueue: []}
  end

  test "plan/2 enqueues in sorted id order" do
    want_a = {:after, :a, 1_000, :a}
    want_b = {:after, :b, 1_000, :b}
    id_a = Journal.effect_id(:door, 1, want_a)
    id_b = Journal.effect_id(:door, 1, want_b)
    {lo, hi} = if id_a <= id_b, do: {id_a, id_b}, else: {id_b, id_a}

    pending = %{
      hi => %{id: hi, want: :later, deadline: 2},
      lo => %{id: lo, want: :first, deadline: 1}
    }

    {_snapshot, %{enqueue: enqueue}} = EffectPlan.plan(snap(1), pending)
    assert Enum.map(enqueue, & &1.id) == [lo, hi]
  end

  test "plan/2 raises when the map key does not match entry.id" do
    want = {:after, :shot, 60_000, :fired}
    id = Journal.effect_id(:door, 1, want)
    other = Journal.effect_id(:door, 2, want)

    pending = %{
      id => %{id: other, want: want, deadline: 70_000}
    }

    assert_raise ArgumentError, ~r/does not match entry.id/, fn ->
      EffectPlan.plan(snap(1), pending)
    end
  end

  test "plan/2 raises on a pending entry missing id or want" do
    id = Journal.effect_id(:door, 1, {:after, :shot, 1, :fired})

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), %{id => %{id: id, deadline: 1}})
    end

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), %{id => %{want: {:after, :shot, 1, :fired}}})
    end

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), %{id => :not_a_map})
    end
  end
end
