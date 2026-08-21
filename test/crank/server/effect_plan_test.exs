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
end
