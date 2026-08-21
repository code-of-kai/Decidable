defmodule Crank.Snapshot.Plain do
  @moduledoc """
  Default `Crank.Snapshot` implementation.

  Version 3 is exactly `%{module, state, memory, visit_seq, engine}`.
  Malformed shape, version, module, and runtime-handle inputs return
  tagged errors; they do not raise `ArgumentError` or `FunctionClauseError`.
  A valid module whose `wants/2` raises, throws, or exits still
  propagates that failure from `Crank.resume/1`. `migrate/2` is a
  one-step fold: v1 adds `visit_seq: 0`, v2 adds `engine: :running`.
  Pending intents are a Store sibling and never appear in a dump.
  """
  @behaviour Crank.Snapshot

  @version 3
  @v3_keys [:module, :state, :memory, :visit_seq, :engine]
  @v2_keys [:module, :state, :memory, :visit_seq]
  @v1_keys [:module, :state, :memory]

  @doc "Current dump version."
  @spec version() :: Crank.Snapshot.version()
  def version, do: @version

  @impl true
  def dump(%Crank{} = machine) do
    case encode(Crank.snapshot(machine)) do
      {:ok, payload} -> {:ok, {@version, payload}}
      {:error, _reason} = error -> error
    end
  end

  def dump(other), do: {:error, {:invalid_machine, other}}

  @impl true
  def load({3, term}) do
    case encode(term) do
      {:ok, payload} -> {:ok, Crank.resume(payload)}
      {:error, _reason} = error -> error
    end
  end

  def load({2, term}) do
    with {:ok, v3} <- migrate(2, term) do
      load({3, v3})
    end
  end

  def load({1, term}) do
    with {:ok, v2} <- migrate(1, term),
         {:ok, v3} <- migrate(2, v2) do
      load({3, v3})
    end
  end

  def load({version, _term}) when is_integer(version) and version > @version do
    {:error, {:unsupported_version, version}}
  end

  def load(other), do: {:error, {:invalid_snapshot, other}}

  @impl true
  def migrate(1, term) when is_map(term) do
    case exact_keys(term, @v1_keys) do
      :ok -> {:ok, Map.put(term, :visit_seq, 0)}
      {:error, _reason} = error -> error
    end
  end

  def migrate(2, term) when is_map(term) do
    case exact_keys(term, @v2_keys) do
      :ok -> {:ok, Map.put(term, :engine, :running)}
      {:error, _reason} = error -> error
    end
  end

  def migrate(version, term) do
    {:error, {:invalid_snapshot, {version, term}}}
  end

  defp encode(term) when is_map(term) do
    with :ok <- exact_keys(term, @v3_keys),
         :ok <- crank_module(term.module),
         :ok <- visit(term.visit_seq),
         :ok <- engine(term.engine),
         :ok <- reject_handles(term.state, [:state]),
         :ok <- reject_handles(term.memory, [:memory]),
         :ok <- engine_handles(term.engine) do
      {:ok, Map.take(term, @v3_keys)}
    end
  end

  defp encode(other), do: {:error, {:invalid_snapshot, other}}

  defp exact_keys(term, keys) do
    extras = Map.drop(term, keys)

    if map_size(extras) == 0 and Enum.all?(keys, &Map.has_key?(term, &1)) do
      :ok
    else
      {:error, {:invalid_snapshot, term}}
    end
  end

  defp crank_module(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :start, 1) and
         function_exported?(module, :turn, 3) do
      :ok
    else
      {:error, {:invalid_module, module}}
    end
  end

  defp crank_module(other), do: {:error, {:invalid_module, other}}

  defp visit(visit) when is_integer(visit) and visit >= 0, do: :ok
  defp visit(other), do: {:error, {:invalid_visit, other}}

  defp engine(:running), do: :ok
  defp engine({:off, _reason}), do: :ok
  defp engine(other), do: {:error, {:invalid_engine, other}}

  defp engine_handles(:running), do: :ok
  defp engine_handles({:off, reason}), do: reject_handles(reason, [:off, :engine])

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
