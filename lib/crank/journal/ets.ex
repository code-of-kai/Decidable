defmodule Crank.Journal.ETS do
  @moduledoc """
  In-memory `Crank.Journal` using ETS.

  Reference implementation and the default for tests. The table is `:public`
  so a `Crank.Server` can read and write it, and is owned by whoever called
  `new/1` (the test process, or a supervisor) so it survives Server crashes.

  Crash-safe recovery is `Crank.Recovery.Store`, not a second Journal impl.
  """
  @behaviour Crank.Journal

  defstruct [:table]

  @type t :: %__MODULE__{table: :ets.tid() | atom()}

  @doc """
  Creates a journal.

  Options:

    * `:name` — create a named table (atom). Default is an unnamed table
      whose tid lives in the returned struct.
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

  @impl true
  def record_fired(%__MODULE__{table: table} = journal, id) do
    true = :ets.insert(table, {{:fired, id}, true})
    journal
  end

  @impl true
  def fired?(%__MODULE__{table: table}, id) do
    :ets.member(table, {:fired, id})
  end

  @impl true
  def put_deadline(%__MODULE__{table: table} = journal, id, deadline)
      when is_integer(deadline) do
    true = :ets.insert(table, {{:deadline, id}, deadline})
    journal
  end

  @impl true
  def get_deadline(%__MODULE__{table: table}, id) do
    case :ets.lookup(table, {:deadline, id}) do
      [{_, deadline}] -> {:ok, deadline}
      [] -> :error
    end
  end

  @impl true
  def delete_deadline(%__MODULE__{table: table} = journal, id) do
    true = :ets.delete(table, {:deadline, id})
    journal
  end

  @impl true
  def prune_through(%__MODULE__{table: table} = journal, machine_id, visit_seq)
      when is_integer(visit_seq) and visit_seq >= 0 do
    keys =
      :ets.foldl(
        fn
          {{kind, {^machine_id, seq, _digest} = id}, _}, acc
          when kind in [:fired, :deadline] and seq < visit_seq ->
            [{kind, id} | acc]

          _, acc ->
            acc
        end,
        [],
        table
      )

    Enum.each(keys, &:ets.delete(table, &1))
    journal
  end
end
