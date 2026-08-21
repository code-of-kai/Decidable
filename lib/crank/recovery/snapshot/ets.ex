defmodule Crank.Recovery.Snapshot.ETS do
  @moduledoc """
  In-memory store for dumped `Crank.Snapshot` terms.

  Holds `{machine_id, {version, term}}`. The table is `:public` and owned by
  whoever called `new/1`, so it survives `Crank.Server` crashes. This is a
  Recovery bag of dumped terms, not a dump format and not
  `Crank.Recovery.Store` (CAS of snapshot plus effect delta). Pair it with
  `Crank.Snapshot.Plain` (or your own impl) for dump/load.
  """

  defstruct [:table]

  @type t :: %__MODULE__{table: :ets.tid() | atom()}

  @doc """
  Creates a snapshot store.

  Options:

    * `:name` — create a named table (atom). Default is unnamed.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    table =
      case Keyword.get(opts, :name) do
        nil -> :ets.new(__MODULE__, [:set, :public])
        name when is_atom(name) -> :ets.new(name, [:named_table, :set, :public])
      end

    %__MODULE__{table: table}
  end

  @doc "Stores a dumped snapshot under `id`."
  @spec put(t(), term(), Crank.Snapshot.dumped()) :: :ok
  def put(%__MODULE__{table: table}, id, {version, _term} = dumped)
      when is_integer(version) and version >= 1 do
    true = :ets.insert(table, {id, dumped})
    :ok
  end

  @doc "Reads a dumped snapshot. `:error` if `id` is missing."
  @spec get(t(), term()) :: {:ok, Crank.Snapshot.dumped()} | :error
  def get(%__MODULE__{table: table}, id) do
    case :ets.lookup(table, id) do
      [{^id, dumped}] -> {:ok, dumped}
      [] -> :error
    end
  end

  @doc "Deletes `id` if present. Always `:ok`."
  @spec delete(t(), term()) :: :ok
  def delete(%__MODULE__{table: table}, id) do
    :ets.delete(table, id)
    :ok
  end
end
