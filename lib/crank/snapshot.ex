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

  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank, Crank.Persistence],
    exports: [Payload, Plain]

  @type version :: pos_integer()
  @type dumped :: {version(), term()}

  @crank_keys [:module, :state, :memory, :wants, :engine, :visit_seq]

  @callback dump(Crank.t() | term()) :: {:ok, dumped()} | {:error, term()}
  @callback load(dumped() | term()) :: {:ok, Crank.t()} | {:error, term()}
  @callback migrate(old_version :: version(), term()) :: {:ok, term()} | {:error, term()}

  @optional_callbacks migrate: 2

  @doc "Dumps `machine` via `impl` (default `Crank.Snapshot.Plain`)."
  @spec dump(term(), module()) :: {:ok, dumped()} | {:error, term()}
  def dump(machine, impl \\ Crank.Snapshot.Plain) do
    with {:ok, machine} <- validate_machine(machine) do
      wrap_dump(impl.dump(machine))
    end
  end

  @doc "Loads a dumped snapshot via `impl` (default `Crank.Snapshot.Plain`)."
  @spec load(term(), module()) :: {:ok, Crank.t()} | {:error, term()}
  def load(dumped, impl \\ Crank.Snapshot.Plain) do
    case dumped do
      {version, _term} when is_integer(version) and version >= 1 ->
        wrap_load(impl.load(dumped))

      other ->
        {:error, {:invalid_snapshot, other}}
    end
  end

  @doc false
  @spec validate_machine(term()) :: {:ok, Crank.t()} | {:error, term()}
  def validate_machine(%Crank{} = machine) do
    extras = Map.drop(machine, [:__struct__ | @crank_keys])
    missing? = Enum.any?(@crank_keys, &(not is_map_key(machine, &1)))

    if missing? or map_size(extras) > 0 do
      {:error, {:invalid_machine, machine}}
    else
      with :ok <- crank_module(machine.module),
           :ok <- wants_list(machine),
           :ok <- visit(machine.visit_seq),
           :ok <- engine(machine.engine) do
        {:ok, machine}
      end
    end
  end

  def validate_machine(other), do: {:error, {:invalid_machine, other}}

  defp wrap_dump({:ok, {version, _term} = dumped})
       when is_integer(version) and version >= 1 do
    {:ok, dumped}
  end

  defp wrap_dump({:error, _reason} = error), do: error
  defp wrap_dump(other), do: {:error, {:invalid_dump, other}}

  defp wrap_load({:ok, %Crank{} = machine}) do
    case validate_machine(machine) do
      {:ok, %Crank{} = machine} -> {:ok, machine}
      {:error, _reason} = error -> error
    end
  end

  defp wrap_load({:ok, other}), do: {:error, {:invalid_load, other}}
  defp wrap_load({:error, _reason} = error), do: error
  defp wrap_load(other), do: {:error, {:invalid_load, other}}

  defp crank_module(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :start, 1) and
         function_exported?(module, :turn, 3) do
      :ok
    else
      {:error, {:invalid_module, module}}
    end
  end

  defp crank_module(other), do: {:error, {:invalid_module, other}}

  defp wants_list(%Crank{wants: wants} = machine) do
    if proper_list?(wants) do
      :ok
    else
      {:error, {:invalid_machine, machine}}
    end
  end

  defp proper_list?([]), do: true
  defp proper_list?([_head | tail]), do: proper_list?(tail)
  defp proper_list?(_other), do: false

  defp visit(visit) when is_integer(visit) and visit >= 0, do: :ok
  defp visit(other), do: {:error, {:invalid_visit, other}}

  defp engine(:running), do: :ok
  defp engine({:off, _reason}), do: :ok
  defp engine(other), do: {:error, {:invalid_engine, other}}
end
