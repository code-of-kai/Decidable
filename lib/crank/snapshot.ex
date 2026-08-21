defmodule Crank.Snapshot do
  @moduledoc """
  Versioned dump/load of a `%Crank{}`.

  Analogous to `:gen_statem`'s `code_change/4` and to Ecto migrations: a
  machine saved under version 1 loads under version 3 by folding `c:migrate/2`
  one step at a time (v1→v2, then v2→v3). A future dump version is
  `{:error, {:unsupported_version, version}}`.

  The library does not choose a storage engine. This behaviour is the
  contract. `Crank.Snapshot.Plain` is the default dump format (module, state,
  memory, visit_seq, engine). `Crank.Recovery.Snapshot.ETS` is the in-memory
  store for dumped terms.

  Production recovery is snapshot plus tail-replay: `load/1` the snapshot,
  `Crank.replay/3` the events after it, and hand `Crank.Journal` the same
  boundary so replayed visits are suppressed and post-snapshot visits fire.
  """

  @type version :: pos_integer()
  @type dumped :: {version(), term()}

  @callback dump(Crank.t() | term()) :: {:ok, dumped()} | {:error, term()}
  @callback load(dumped() | term()) :: {:ok, Crank.t()} | {:error, term()}
  @callback migrate(old_version :: version(), term()) :: {:ok, term()} | {:error, term()}

  @optional_callbacks migrate: 2

  @doc "Dumps `machine` via `impl` (default `Crank.Snapshot.Plain`)."
  @spec dump(term(), module()) :: {:ok, dumped()} | {:error, term()}
  def dump(machine, impl \\ Crank.Snapshot.Plain) do
    wrap_dump(impl.dump(machine))
  end

  @doc "Loads a dumped snapshot via `impl` (default `Crank.Snapshot.Plain`)."
  @spec load(dumped(), module()) :: {:ok, Crank.t()} | {:error, term()}
  def load(dumped, impl \\ Crank.Snapshot.Plain) do
    wrap_load(impl.load(dumped))
  end

  defp wrap_dump({:ok, {version, _term} = dumped})
       when is_integer(version) and version >= 1 do
    {:ok, dumped}
  end

  defp wrap_dump({:error, _reason} = error), do: error
  defp wrap_dump(other), do: {:error, {:invalid_dump, other}}

  defp wrap_load({:ok, %Crank{} = machine}), do: {:ok, machine}
  defp wrap_load({:ok, other}), do: {:error, {:invalid_load, other}}
  defp wrap_load({:error, _reason} = error), do: error
  defp wrap_load(other), do: {:error, {:invalid_load, other}}
end
