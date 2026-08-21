defmodule Crank.Recovery.Store do
  @moduledoc """
  One atomic commit of a machine image plus its effect delta.

  This is the durability port. Telemetry is observation, not this port.
  `Crank.Journal` is a process-local fired-marker, not this port.

  Live `Crank.turn/2` does not go through the store. The shell computes a
  snapshot and a delta, then `commit/5`. Dispatch happens after a successful
  commit. `load/2` is for restart.

  `expected_version` is `0` for a machine that has never been stored.
  """

  @typedoc "Monotonic store version for one `machine_id`. `0` means not stored."
  @type version :: non_neg_integer()

  @typedoc "Caller-chosen identity, stable across restarts."
  @type machine_id :: term()

  @typedoc "Restorable image. `engine` is required here even if older snapshots omitted it."
  @type snapshot :: %{
          module: module(),
          state: term(),
          memory: term(),
          visit_seq: non_neg_integer(),
          engine: :running | {:off, term()}
        }

  @typedoc "One declared effect at a visit, keyed by effect id."
  @type intent :: %{
          id: Crank.Journal.effect_id(),
          want: Crank.want(),
          status: :pending | :fired | :canceled,
          due_at: integer() | nil
        }

  @typedoc "Mutations applied atomically with the snapshot."
  @type delta :: %{
          optional(:enqueue) => [intent()],
          optional(:complete) => [Crank.Journal.effect_id()],
          optional(:cancel) => [Crank.Journal.effect_id()]
        }

  @type t :: struct()

  @callback load(t(), machine_id()) ::
              :not_found
              | {:ok, version(), snapshot(), [intent()]}
              | {:error, term()}

  @callback commit(t(), machine_id(), version(), snapshot(), delta()) ::
              {:ok, version()} | {:error, :conflict} | {:error, term()}

  @doc "Loads the last committed image and remaining pending intents."
  @spec load(t() | nil, machine_id()) ::
          :not_found
          | {:ok, version(), snapshot(), [intent()]}
          | {:error, term()}
  def load(nil, _id), do: {:error, :no_store}
  def load(%mod{} = store, id), do: mod.load(store, id)

  @doc """
  Atomically replaces the image and applies `delta`.

  `expected_version` must match the stored version (`0` if `:not_found`).
  Success returns the new version (`expected_version + 1`).
  """
  @spec commit(t() | nil, machine_id(), version(), snapshot(), delta()) ::
          {:ok, version()} | {:error, :conflict | :no_store}
  def commit(nil, _id, _expected, _snapshot, _delta), do: {:error, :no_store}

  def commit(%mod{} = store, id, expected, snapshot, delta)
      when is_integer(expected) and expected >= 0 and is_map(delta) do
    _ = required_snapshot!(snapshot)
    mod.commit(store, id, expected, snapshot, delta)
  end

  @doc """
  Builds a codec snapshot plus an enqueue-only delta from a machine image
  and shell pending. Extra keys (including `pending` from
  `Crank.Server.snapshot/1`) are dropped. Does not commit. Live `turn/2`
  does not call this.
  """
  @spec plan(map(), map()) :: {snapshot(), delta()}
  def plan(image, pending) when is_map(image) and is_map(pending) do
    snapshot =
      required_snapshot!(%{
        module: image.module,
        state: image.state,
        memory: image.memory,
        visit_seq: image.visit_seq,
        engine: image.engine
      })

    enqueue =
      Enum.flat_map(pending, fn
        {_id, %{id: id, want: want} = entry} ->
          [
            %{
              id: id,
              want: want,
              status: :pending,
              due_at: Map.get(entry, :deadline)
            }
          ]

        _ ->
          []
      end)

    {snapshot, %{enqueue: enqueue}}
  end

  defp required_snapshot!(
         %{module: _, state: _, memory: _, visit_seq: visit, engine: _} = snapshot
       )
       when is_integer(visit) and visit >= 0 do
    snapshot
  end

  defp required_snapshot!(other) do
    raise ArgumentError,
          "Recovery.Store snapshot requires module, state, memory, visit_seq (>= 0), and engine, got: #{inspect(other)}"
  end
end
