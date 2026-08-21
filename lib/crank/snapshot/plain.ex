defmodule Crank.Snapshot.Plain do
  @moduledoc """
  Default `Crank.Snapshot` implementation.

  Version 3 is exactly `%{module, state, memory, visit_seq, engine}`.
  Malformed shape, version, module, and runtime-handle inputs return
  tagged errors; they do not raise `ArgumentError` or `FunctionClauseError`.
  Current v3 shape is `Crank.Snapshot.Payload` before module hydration.
  A valid module whose `wants/2` raises, throws, or exits still
  propagates that failure from `Crank.resume/1`. `migrate/2` is a
  one-step fold: v1 adds `visit_seq: 0`, v2 adds `engine: :running`.
  Pending intents are a Store sibling and never appear in a dump.
  """
  @behaviour Crank.Snapshot

  alias Crank.Snapshot.Payload

  @version 3
  @v2_keys [:module, :state, :memory, :visit_seq]
  @v1_keys [:module, :state, :memory]

  @doc "Current dump version."
  @spec version() :: Crank.Snapshot.version()
  def version, do: @version

  @impl true
  def dump(machine) do
    with {:ok, machine} <- Crank.Snapshot.validate_machine(machine),
         {:ok, payload} <- encode(Crank.snapshot(machine)) do
      {:ok, {@version, payload}}
    end
  end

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

  defp encode(term) do
    with {:ok, payload} <- Payload.validate(term),
         :ok <- crank_module(payload.module) do
      {:ok, payload}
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

  defp exact_keys(term, keys) do
    extras = Map.drop(term, keys)

    if map_size(extras) == 0 and Enum.all?(keys, &is_map_key(term, &1)) do
      :ok
    else
      {:error, {:invalid_snapshot, term}}
    end
  end
end
