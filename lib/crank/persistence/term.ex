defmodule Crank.Persistence.Term do
  @moduledoc """
  Callback-free recursive portability for persisted terms.

  Rejects pid, port, ref, and fun anywhere in the term, including map
  keys. Improper lists are tagged with a path. This is not a snapshot
  codec: `Crank.Snapshot.Payload` and `Crank.Recovery.Store` both call
  it.
  """

  @type error ::
          {:runtime_handle, [term()], term()}
          | {:improper_list, [term()], term()}

  @doc """
  Walks `term` under a prefix given in reported order.

  `portable(pid, [:engine, :off])` reports `[:engine, :off]`. Nested
  steps are prepended onto the reversed prefix internally and reversed
  once at the error.
  """
  @spec portable(term(), [term()]) :: :ok | {:error, error()}
  def portable(term, prefix \\ []) when is_list(prefix) do
    reject_handles(term, Enum.reverse(prefix))
  end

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
