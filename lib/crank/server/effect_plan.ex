defmodule Crank.Server.EffectPlan do
  @moduledoc """
  Pure translation from a machine image plus shell pending into a Store
  snapshot and enqueue-only delta.

  `Crank.Recovery.Store` is the atomic load/commit port. It does not
  inspect Adapter pending. This module lives on the shell.

  Live `turn/2` does not call this. Does not commit.
  """

  alias Crank.Recovery.Store

  @spec plan(map(), map()) :: {Store.snapshot(), Store.delta()}
  def plan(image, pending) when is_map(image) and is_map(pending) do
    snapshot =
      Store.snapshot!(%{
        module: image.module,
        state: image.state,
        memory: image.memory,
        visit_seq: image.visit_seq,
        engine: image.engine
      })

    enqueue =
      Enum.flat_map(pending, fn
        {_id, %{id: id, want: want} = entry} ->
          [
            %{
              id: id,
              want: want,
              status: :pending,
              due_at: Map.get(entry, :deadline)
            }
          ]

        _ ->
          []
      end)

    {snapshot, %{enqueue: enqueue}}
  end
end
