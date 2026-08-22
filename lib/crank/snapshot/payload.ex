defmodule Crank.Snapshot.Payload do
  @moduledoc """
  Callback-free current-payload gate for a restorable five-key snapshot.

  Exact keys `module, state, memory, visit_seq, engine`. `module` is an
  atom only: this module does not call `Code.ensure_loaded/1` or
  `wants/2`. Nested runtime handles are rejected via
  `Crank.Persistence.Term`. Used by `Crank.Snapshot.Plain` before module
  hydration. Store translates shape errors to `{:invalid_snapshot, snapshot}`.
  """

  alias Crank.Persistence.Term

  @keys [:module, :state, :memory, :visit_seq, :engine]

  @type error ::
          {:invalid_snapshot, term()}
          | {:invalid_module, term()}
          | {:invalid_visit, term()}
          | {:invalid_engine, term()}
          | Term.error()

  @doc "Validates a current five-key snapshot map."
  @spec validate(term()) :: {:ok, map()} | {:error, error()}
  def validate(term) when is_map(term) do
    with :ok <- exact_keys(term),
         :ok <- atom_module(term.module),
         :ok <- visit(term.visit_seq),
         :ok <- engine(term.engine),
         :ok <- Term.portable(term.state, [:state]),
         :ok <- Term.portable(term.memory, [:memory]),
         :ok <- engine_handles(term.engine) do
      {:ok, Map.take(term, @keys)}
    end
  end

  def validate(other), do: {:error, {:invalid_snapshot, other}}

  defp exact_keys(term) do
    extras = Map.drop(term, @keys)

    if map_size(extras) == 0 and Enum.all?(@keys, &is_map_key(term, &1)) do
      :ok
    else
      {:error, {:invalid_snapshot, term}}
    end
  end

  defp atom_module(module) when is_atom(module), do: :ok
  defp atom_module(other), do: {:error, {:invalid_module, other}}

  defp visit(visit) when is_integer(visit) and visit >= 0, do: :ok
  defp visit(other), do: {:error, {:invalid_visit, other}}

  defp engine(:running), do: :ok
  defp engine({:off, _reason}), do: :ok
  defp engine(other), do: {:error, {:invalid_engine, other}}

  defp engine_handles(:running), do: :ok
  defp engine_handles({:off, reason}), do: Term.portable(reason, [:off, :engine])
end
