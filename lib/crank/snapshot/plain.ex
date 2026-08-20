defmodule Crank.Snapshot.Plain do
  @moduledoc """
  Default `Crank.Snapshot` implementation.

  Version 2 is `%{module, state, memory, visit_seq}`. Version 1 is the
  pre-visit-seq map `%{module, state, memory}`; `migrate/2` fills
  `visit_seq: 0`.
  """
  @behaviour Crank.Snapshot

  @version 2

  @doc "Current dump version."
  @spec version() :: Crank.Snapshot.version()
  def version, do: @version

  @impl true
  def dump(%Crank{} = machine) do
    {@version,
     %{
       module: machine.module,
       state: machine.state,
       memory: machine.memory,
       visit_seq: machine.visit_seq
     }}
  end

  @impl true
  def load({2, %{module: _, state: _, memory: _} = term}) do
    {:ok, Crank.resume(term)}
  end

  def load({1, term}) when is_map(term) do
    load({2, migrate(1, term)})
  end

  def load(other), do: {:error, {:invalid_snapshot, other}}

  @impl true
  def migrate(1, term) when is_map(term) do
    Map.put_new(term, :visit_seq, 0)
  end
end
