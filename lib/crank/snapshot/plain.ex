defmodule Crank.Snapshot.Plain do
  @moduledoc """
  Default `Crank.Snapshot` implementation.

  Version 3 is `%{module, state, memory, visit_seq, engine}`. Version 2 is
  the pre-engine map; `migrate/2` fills `engine: :running`. Version 1 is
  the pre-visit-seq map; `migrate/2` fills `visit_seq: 0` then engine.
  """
  @behaviour Crank.Snapshot

  @version 3

  @doc "Current dump version."
  @spec version() :: Crank.Snapshot.version()
  def version, do: @version

  @impl true
  def dump(%Crank{} = machine) do
    {@version, Crank.snapshot(machine)}
  end

  @impl true
  def load({3, %{module: _, state: _, memory: _} = term}) do
    {:ok, Crank.resume(term)}
  end

  def load({2, term}) when is_map(term) do
    load({3, migrate(2, term)})
  end

  def load({1, term}) when is_map(term) do
    load({3, migrate(1, term)})
  end

  def load(other), do: {:error, {:invalid_snapshot, other}}

  @impl true
  def migrate(1, term) when is_map(term) do
    term
    |> Map.put_new(:visit_seq, 0)
    |> Map.put_new(:engine, :running)
  end

  def migrate(2, term) when is_map(term) do
    Map.put_new(term, :engine, :running)
  end
end
