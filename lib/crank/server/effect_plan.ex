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
      pending
      |> Enum.sort_by(fn {id, _entry} -> id end)
      |> Enum.map(&intent!/1)

    {snapshot, %{enqueue: enqueue}}
  end

  defp intent!({id, %{id: id, want: want} = entry}) do
    %{id: id, want: want, status: :pending, due_at: Map.get(entry, :deadline)}
  end

  defp intent!({key, %{id: id} = entry}) when key != id do
    raise ArgumentError,
          "EffectPlan pending key #{inspect(key)} does not match entry.id #{inspect(id)}, entry: #{inspect(entry)}"
  end

  defp intent!({key, other}) do
    raise ArgumentError,
          "EffectPlan pending entry for #{inspect(key)} requires :id and :want, got: #{inspect(other)}"
  end
end
