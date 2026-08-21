defmodule Crank.Recovery.Store.ETS do
  @moduledoc """
  In-memory `Crank.Recovery.Store`. Reference implementation and the test store.

  One row per `machine_id`: `{id, version, snapshot, pending_intents}`.
  The table is `:public` with write concurrency so many processes can CAS
  the same id. Creation is `:ets.insert_new/2`. Updates are
  `:ets.select_replace/2` with the key bound as `:"$1"` and an `=:=`
  guard, so ids that are match-spec atoms (`:_`, `:"$1"`) compare as data.
  `commit/5` replaces the whole row with the given snapshot and already-
  validated pending list. It does not apply a delta. `load/2` returns
  `{:error, {:invalid_row, row}}` when lookup is a single object that is
  not that four-tuple; it does not raise.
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

      [row] ->
        {:error, {:invalid_row, row}}
    end
  end

  @impl true
  def commit(%__MODULE__{table: table}, id, 0, snapshot, next_pending)
      when is_list(next_pending) do
    row = {id, 1, snapshot, next_pending}

    if :ets.insert_new(table, row) do
      {:ok, 1}
    else
      {:error, :conflict}
    end
  end

  def commit(%__MODULE__{table: table}, id, expected, snapshot, next_pending)
      when is_integer(expected) and expected > 0 and is_list(next_pending) do
    cas_replace(table, id, expected, snapshot, next_pending)
  end

  # Bind the key as `:"$1"` and `=:=` `{const, id}` so match-spec atoms
  # (`:_`, `:"$1"`) and nested forms compare as data. Do not put `id` in
  # the head: `:"$1"` would bind every key and replace every matching row.
  # `==` would also match `1` to `1.0`. Reuse `:"$1"` in the body;
  # `{const, whole_row}` is not a valid select_replace body. `next` is a
  # positive integer spec literal, not `{const, next}`.
  defp cas_replace(table, id, expected, snapshot, new_pending) do
    next = expected + 1

    replaced =
      :ets.select_replace(table, [
        {
          {:"$1", expected, :"$2", :"$3"},
          [{:"=:=", :"$1", {:const, id}}],
          [{{:"$1", next, {:const, snapshot}, {:const, new_pending}}}]
        }
      ])

    if replaced == 1, do: {:ok, next}, else: {:error, :conflict}
  end
end
