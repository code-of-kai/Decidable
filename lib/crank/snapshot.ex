defmodule Crank.Snapshot do
  @moduledoc """
  Versioned dump/load of a `%Crank{}`.

  Analogous to `:gen_statem`'s `code_change/4` and to Ecto migrations: a
  machine saved under version 1 loads under version 3 by folding `c:migrate/2`.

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

  @callback dump(Crank.t()) :: dumped()
  @callback load(dumped()) :: {:ok, Crank.t()} | {:error, term()}
  @callback migrate(old_version :: version(), term()) :: term()

  @optional_callbacks migrate: 2

  @doc "Dumps `machine` via `impl` (default `Crank.Snapshot.Plain`)."
  @spec dump(Crank.t(), module()) :: dumped()
  def dump(%Crank{} = machine, impl \\ Crank.Snapshot.Plain) do
    impl.dump(machine)
  end

  @doc "Loads a dumped snapshot via `impl` (default `Crank.Snapshot.Plain`)."
  @spec load(dumped(), module()) :: {:ok, Crank.t()} | {:error, term()}
  def load(dumped, impl \\ Crank.Snapshot.Plain) do
    impl.load(dumped)
  end
end
