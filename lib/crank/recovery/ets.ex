defmodule Crank.Recovery.Store.ETS do
  @moduledoc """
  In-memory `Crank.Recovery.Store`. Reference implementation and the test store.

  One row per `machine_id`: `{id, version, snapshot, pending_intents}`.
  The table is `:public` so a Server and a test process can share it.
  """
  @behaviour Crank.Recovery.Store

  defstruct [:table]

  @type t :: %__MODULE__{table: :ets.tid() | atom()}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    table =
      case Keyword.get(opts, :name) do
        nil ->
          :ets.new(__MODULE__, [:set, :public])

        name when is_atom(name) ->
          :ets.new(name, [:named_table, :set, :public])
      end

    %__MODULE__{table: table}
  end

  @impl true
  def load(%__MODULE__{table: table}, id) do
    case :ets.lookup(table, id) do
      [{^id, version, snapshot, pending}] ->
        {:ok, version, snapshot, pending}

      [] ->
        :not_found
    end
  end

  @impl true
  def commit(%__MODULE__{table: table}, id, expected, snapshot, delta) do
    current =
      case :ets.lookup(table, id) do
        [{^id, version, _snap, pending}] -> {version, pending}
        [] -> {0, []}
      end

    case current do
      {^expected, pending} ->
        next = expected + 1
        new_pending = apply_delta(pending, delta)
        true = :ets.insert(table, {id, next, snapshot, new_pending})
        {:ok, next}

      {_other, _} ->
        {:error, :conflict}
    end
  end

  defp apply_delta(pending, delta) do
    enqueued = Map.get(delta, :enqueue, [])
    completed = MapSet.new(Map.get(delta, :complete, []))
    canceled = MapSet.new(Map.get(delta, :cancel, []))
    drop = MapSet.union(completed, canceled)

    kept = Enum.reject(pending, fn %{id: intent_id} -> MapSet.member?(drop, intent_id) end)
    added = Enum.reject(enqueued, fn %{id: intent_id} -> MapSet.member?(drop, intent_id) end)
    kept ++ added
  end
end
