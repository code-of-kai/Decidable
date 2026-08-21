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

    pending = [
      %{id: id, want: want, deadline: 70_000, event: :fired, kind: {:named, :shot}}
    ]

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
    refute Map.has_key?(intent, :status)
    assert intent.due_at == 70_000

    assert {:ok, 1} == Store.commit(store, :door, 0, snapshot, delta)
    assert {:ok, 1, ^snapshot, [^intent]} = Store.load(store, :door)
  end

  test "plan/2 with empty pending enqueues nothing" do
    {snapshot, delta} = EffectPlan.plan(snap(0), [])
    assert snapshot == snap(0)
    assert delta == %{enqueue: []}
  end

  test "plan/2 preserves declaration order, not id order" do
    want_a = {:after, :a, 1_000, :a}
    want_b = {:after, :b, 1_000, :b}
    id_a = Journal.effect_id(:door, 1, want_a)
    id_b = Journal.effect_id(:door, 1, want_b)
    {lo, hi} = if id_a <= id_b, do: {id_a, id_b}, else: {id_b, id_a}

    pending = [
      %{id: hi, want: :later, deadline: 2},
      %{id: lo, want: :first, deadline: 1}
    ]

    {_snapshot, %{enqueue: enqueue}} = EffectPlan.plan(snap(1), pending)
    assert Enum.map(enqueue, & &1.id) == [hi, lo]
  end

  test "plan/2 raises when pending is a map" do
    assert_raise ArgumentError, ~r/declaration order/, fn ->
      EffectPlan.plan(snap(1), %{})
    end
  end

  test "plan/2 raises on a pending entry missing id or want" do
    id = Journal.effect_id(:door, 1, {:after, :shot, 1, :fired})

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), [%{id: id, deadline: 1}])
    end

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), [%{want: {:after, :shot, 1, :fired}}])
    end

    assert_raise ArgumentError, ~r/requires :id and :want/, fn ->
      EffectPlan.plan(snap(1), [:not_a_map])
    end
  end
end
