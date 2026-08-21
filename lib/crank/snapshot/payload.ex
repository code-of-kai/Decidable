defmodule Crank.Snapshot.Payload do
  @moduledoc """
  Callback-free current-payload gate for a restorable five-key snapshot.

  Exact keys `module, state, memory, visit_seq, engine`. `module` is an
  atom only: this module does not call `Code.ensure_loaded/1` or
  `wants/2`. Nested pid, port, ref, and fun values are rejected with a
  path, including map keys and `{:off, reason}`. Improper lists are
  tagged. Used by `Crank.Snapshot.Plain` before module hydration and by
  `Crank.Recovery.Store` on commit and load.
  """

  @keys [:module, :state, :memory, :visit_seq, :engine]

  @type error ::
          {:invalid_snapshot, term()}
          | {:invalid_module, term()}
          | {:invalid_visit, term()}
          | {:invalid_engine, term()}
          | {:runtime_handle, [term()], term()}
          | {:improper_list, [term()], term()}

  @doc "Validates a current five-key snapshot map."
  @spec validate(term()) :: {:ok, map()} | {:error, error()}
  def validate(term) when is_map(term) do
    with :ok <- exact_keys(term),
         :ok <- atom_module(term.module),
         :ok <- visit(term.visit_seq),
         :ok <- engine(term.engine),
         :ok <- portable(term.state, [:state]),
         :ok <- portable(term.memory, [:memory]),
         :ok <- engine_handles(term.engine) do
      {:ok, Map.take(term, @keys)}
    end
  end

  def validate(other), do: {:error, {:invalid_snapshot, other}}

  @doc "Rejects pid, port, ref, and fun anywhere in `term`."
  @spec portable(term(), [term()]) :: :ok | {:error, error()}
  def portable(term, path \\ []) when is_list(path) do
    reject_handles(term, path)
  end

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
  defp engine_handles({:off, reason}), do: portable(reason, [:off, :engine])

  defp reject_handles(term, path)
       when is_pid(term) or is_port(term) or is_reference(term) or is_function(term) do
    {:error, {:runtime_handle, Enum.reverse(path), term}}
  end

  defp reject_handles(%_{} = struct, path) do
    struct
    |> Map.from_struct()
    |> reject_handles(path)
  end

  defp reject_handles(term, path) when is_map(term) do
    Enum.reduce_while(term, :ok, fn pair, :ok -> map_pair(pair, path) end)
  end

  defp reject_handles(term, path) when is_list(term) do
    reject_list(term, path, 0)
  end

  defp reject_handles(term, path) when is_tuple(term) do
    term
    |> Tuple.to_list()
    |> reject_handles(path)
  end

  defp reject_handles(_term, _path), do: :ok

  defp reject_list([], _path, _index), do: :ok

  defp reject_list([value | tail], path, index) do
    with :ok <- reject_handles(value, [index | path]) do
      reject_list(tail, path, index + 1)
    end
  end

  defp reject_list(improper, path, index) do
    {:error, {:improper_list, Enum.reverse([{:tail, index} | path]), improper}}
  end

  defp map_pair({key, value}, path) do
    with :ok <- reject_handles(key, [{:key, key} | path]),
         :ok <- reject_handles(value, [key | path]) do
      {:cont, :ok}
    else
      error -> {:halt, error}
    end
  end
end
