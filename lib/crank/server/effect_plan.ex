defmodule Crank.Server.EffectPlan do
  @moduledoc """
  Pure translation from a machine image plus an ordered live pending list
  into a Store snapshot and enqueue-only delta.

  `Crank.Recovery.Store` is the atomic load/commit port. It does not
  inspect Adapter pending. This module lives on the shell.

  Pending is a list in declaration order. The Store live set keeps that
  order. `plan/2` does not sort by id and does not attach a status.

  Live `turn/2` does not call this. Does not commit.
  """

  alias Crank.Recovery.Store

  @spec plan(map(), [map()]) :: {Store.snapshot(), Store.delta()}
  def plan(image, pending) when is_map(image) and is_list(pending) do
    snapshot =
      Store.snapshot!(%{
        module: image.module,
        state: image.state,
        memory: image.memory,
        visit_seq: image.visit_seq,
        engine: image.engine
      })

    {snapshot, %{enqueue: Enum.map(pending, &intent!/1)}}
  end

  def plan(_image, pending) do
    raise ArgumentError,
          "EffectPlan.plan/2 pending must be a list in declaration order, got: #{inspect(pending)}"
  end

  defp intent!(%{id: id, want: want} = entry) do
    %{id: id, want: want, due_at: Map.get(entry, :deadline, Map.get(entry, :due_at))}
  end

  defp intent!(other) do
    raise ArgumentError,
          "EffectPlan pending entry requires :id and :want, got: #{inspect(other)}"
  end
end
