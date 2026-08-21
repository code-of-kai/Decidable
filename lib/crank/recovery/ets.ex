defmodule Crank.Recovery.Store.ETS do
  @moduledoc """
  In-memory `Crank.Recovery.Store`. Reference implementation and the test store.

  One row per `machine_id`: `{id, version, snapshot, pending_intents}`.
  The table is `:public` with write concurrency so many processes can CAS
  the same id. Creation is `:ets.insert_new/2`. Updates are
  `:ets.select_replace/2` on the expected version.
  """
  @behaviour Crank.Recovery.Store

  defstruct [:table]

  @type t :: %__MODULE__{table: :ets.tid() | atom()}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    table =
      case Keyword.get(opts, :name) do
        nil ->
          :ets.new(__MODULE__, [:set, :public, write_concurrency: true, read_concurrency: true])

        name when is_atom(name) ->
          :ets.new(name, [
            :named_table,
            :set,
            :public,
            write_concurrency: true,
            read_concurrency: true
          ])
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
  def commit(%__MODULE__{table: table}, id, 0, snapshot, delta) do
    row = {id, 1, snapshot, apply_delta([], delta)}

    if :ets.insert_new(table, row) do
      {:ok, 1}
    else
      {:error, :conflict}
    end
  end

  def commit(%__MODULE__{table: table}, id, expected, snapshot, delta)
      when is_integer(expected) and expected > 0 do
    case :ets.lookup(table, id) do
      [{^id, ^expected, _snap, pending}] ->
        next = expected + 1
        new_pending = apply_delta(pending, delta)

        replaced =
          :ets.select_replace(table, [
            {{id, expected, :_, :_}, [], [{:const, {id, next, snapshot, new_pending}}]}
          ])

        if replaced == 1, do: {:ok, next}, else: {:error, :conflict}

      _ ->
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
