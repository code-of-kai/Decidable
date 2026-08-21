defmodule Crank.Recovery.Store.ETS do
  @moduledoc """
  In-memory `Crank.Recovery.Store`. Reference implementation and the test store.

  One row per `machine_id`: `{id, version, snapshot, pending_intents}`.
  The table is `:public` with write concurrency so many processes can CAS
  the same id. Creation is `:ets.insert_new/2`. Updates are
  `:ets.select_replace/2` with the key bound as `:"$1"` and an `=:=`
  guard, so ids that are match-spec atoms (`:_`, `:"$1"`) compare as data.
  Deltas go through `Crank.Recovery.Store.apply_delta/2` before the CAS;
  an invalid delta does not write.
  """
  @behaviour Crank.Recovery.Store

  alias Crank.Recovery.Store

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
    case Store.apply_delta([], delta) do
      {:ok, pending} ->
        row = {id, 1, snapshot, pending}

        if :ets.insert_new(table, row) do
          {:ok, 1}
        else
          {:error, :conflict}
        end

      {:error, reason} ->
        {:error, {:invalid_delta, reason}}
    end
  end

  def commit(%__MODULE__{table: table}, id, expected, snapshot, delta)
      when is_integer(expected) and expected > 0 do
    case :ets.lookup(table, id) do
      [{^id, ^expected, _snap, pending}] ->
        case Store.apply_delta(pending, delta) do
          {:ok, new_pending} ->
            cas_replace(table, id, expected, snapshot, new_pending)

          {:error, reason} ->
            {:error, {:invalid_delta, reason}}
        end

      _ ->
        {:error, :conflict}
    end
  end

  # Bind the key as `:"$1"` and require `=:=` against `{const, id}` so keys
  # that are match-spec atoms (`:_`, `:"$1"`) compare as data. Reuse `:"$1"`
  # in the replacement tuple: `{const, whole_row}` is not a valid
  # select_replace body.
  defp cas_replace(table, id, expected, snapshot, new_pending) do
    next = expected + 1

    replaced =
      :ets.select_replace(table, [
        {
          {:"$1", expected, :"$2", :"$3"},
          [{:"=:=", :"$1", {:const, id}}],
          [{{:"$1", {:const, next}, {:const, snapshot}, {:const, new_pending}}}]
        }
      ])

    if replaced == 1, do: {:ok, next}, else: {:error, :conflict}
  end
end
