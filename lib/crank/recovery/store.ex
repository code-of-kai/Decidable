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

  @typedoc """
  One live declared effect. The pending list is the live set: completed and
  canceled ids are dropped, not stored with a status.
  """
  @type intent :: %{
          id: Crank.Journal.effect_id(),
          want: Crank.want(),
          due_at: integer() | nil
        }

  @typedoc "Mutations applied atomically with the snapshot, in reducer order."
  @type delta :: %{
          optional(:enqueue) => [intent()],
          optional(:complete) => [Crank.Journal.effect_id()],
          optional(:cancel) => [Crank.Journal.effect_id()]
        }

  @typedoc "Why `apply_delta/2` rejected a mutation. The live set is unchanged."
  @type delta_error ::
          {:duplicate, term()}
          | {:unknown, term()}
          | {:conflict, term()}
          | {:malformed, term()}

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
          {:ok, version()} | {:error, :conflict | :no_store | {:invalid_delta, delta_error()}}
  def commit(nil, _id, _expected, _snapshot, _delta), do: {:error, :no_store}

  def commit(%mod{} = store, id, expected, snapshot, delta)
      when is_integer(expected) and expected >= 0 and is_map(delta) do
    snapshot = snapshot!(snapshot)
    mod.commit(store, id, expected, snapshot, delta)
  end

  @doc """
  Pure live-set reducer. Shared by every Store backend.

  Applies `enqueue`, then `complete`, then `cancel`. Enqueue appends in
  given order. Complete and cancel drop by id and keep remaining order.
  Re-enqueue of a live id is `{:duplicate, id}`. Complete/cancel of an
  unknown id is `{:unknown, id}`. The same id in both complete and cancel
  is `{:conflict, id}`. Malformed entries do not apply. Nothing in the
  input list is mutated in place; on error the caller must not persist.
  """
  @spec apply_delta([intent()], delta()) :: {:ok, [intent()]} | {:error, delta_error()}
  def apply_delta(pending, delta) when is_list(pending) and is_map(delta) do
    with :ok <- validate_delta(delta),
         {:ok, pending} <- enqueue_all(pending, Map.get(delta, :enqueue, [])),
         :ok <- reject_complete_cancel_overlap(delta),
         {:ok, pending} <- drop_all(pending, Map.get(delta, :complete, [])) do
      drop_all(pending, Map.get(delta, :cancel, []))
    end
  end

  def apply_delta(pending, delta) do
    {:error, {:malformed, {pending, delta}}}
  end

  @doc """
  Accepts a codec snapshot (`module, state, memory, visit_seq, engine`).
  Extra keys are not kept. Raises `ArgumentError` when required fields are
  missing. Does not inspect pending.
  """
  @spec snapshot!(map()) :: snapshot()
  def snapshot!(%{module: _, state: _, memory: _, visit_seq: visit, engine: _} = snapshot)
      when is_integer(visit) and visit >= 0 do
    Map.take(snapshot, [:module, :state, :memory, :visit_seq, :engine])
  end

  def snapshot!(other) do
    raise ArgumentError,
          "Recovery.Store snapshot requires module, state, memory, visit_seq (>= 0), and engine, got: #{inspect(other)}"
  end

  @delta_keys MapSet.new([:enqueue, :complete, :cancel])

  defp validate_delta(delta) do
    extra = MapSet.difference(MapSet.new(Map.keys(delta)), @delta_keys)
    enqueue = Map.get(delta, :enqueue, [])
    complete = Map.get(delta, :complete, [])
    cancel = Map.get(delta, :cancel, [])

    cond do
      MapSet.size(extra) > 0 ->
        {:error, {:malformed, delta}}

      not is_list(enqueue) ->
        {:error, {:malformed, enqueue}}

      not is_list(complete) ->
        {:error, {:malformed, complete}}

      not is_list(cancel) ->
        {:error, {:malformed, cancel}}

      true ->
        case {first_duplicate(complete), first_duplicate(cancel)} do
          {id, _} when id != nil -> {:error, {:duplicate, id}}
          {_, id} when id != nil -> {:error, {:duplicate, id}}
          _ -> :ok
        end
    end
  end

  defp first_duplicate(ids) do
    ids
    |> Enum.reduce_while(MapSet.new(), &take_duplicate/2)
    |> duplicate_result()
  end

  defp take_duplicate(id, seen) do
    if MapSet.member?(seen, id),
      do: {:halt, {:dup, id}},
      else: {:cont, MapSet.put(seen, id)}
  end

  defp duplicate_result({:dup, id}), do: id
  defp duplicate_result(%MapSet{}), do: nil

  defp reject_complete_cancel_overlap(delta) do
    complete = Map.get(delta, :complete, [])
    cancel = Map.get(delta, :cancel, [])

    case first_overlap(complete, cancel) do
      nil -> :ok
      id -> {:error, {:conflict, id}}
    end
  end

  defp first_overlap(left, right) do
    right_set = MapSet.new(right)
    Enum.find(left, &MapSet.member?(right_set, &1))
  end

  defp enqueue_all(pending, []), do: {:ok, pending}

  defp enqueue_all(pending, intents) do
    live = ids(pending)

    intents
    |> Enum.reduce_while({:ok, {Enum.reverse(pending), live}}, &enqueue_one/2)
    |> unwrap_acc()
  end

  defp enqueue_one(intent, {:ok, {acc, live}}) do
    case normalize_intent(intent) do
      {:ok, %{id: id} = normalized} -> append_or_duplicate(id, normalized, acc, live)
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp append_or_duplicate(id, normalized, acc, live) do
    if MapSet.member?(live, id) do
      {:halt, {:error, {:duplicate, id}}}
    else
      {:cont, {:ok, {[normalized | acc], MapSet.put(live, id)}}}
    end
  end

  defp unwrap_acc({:ok, {acc, _live}}), do: {:ok, Enum.reverse(acc)}
  defp unwrap_acc({:error, reason}), do: {:error, reason}

  defp drop_all(pending, []), do: {:ok, pending}

  defp drop_all(pending, drop_ids) do
    drop_ids
    |> Enum.reduce_while({:ok, {pending, ids(pending)}}, &drop_one/2)
    |> unwrap_drop()
  end

  defp drop_one(id, {:ok, {acc, live}}) do
    if MapSet.member?(live, id) do
      kept = Enum.reject(acc, &(&1.id === id))
      {:cont, {:ok, {kept, MapSet.delete(live, id)}}}
    else
      {:halt, {:error, {:unknown, id}}}
    end
  end

  defp unwrap_drop({:ok, {acc, _live}}), do: {:ok, acc}
  defp unwrap_drop({:error, reason}), do: {:error, reason}

  defp ids(pending), do: MapSet.new(pending, & &1.id)

  defp normalize_intent(%{id: id, want: want} = intent) do
    extras = Map.drop(intent, [:id, :want, :due_at])

    cond do
      map_size(extras) > 0 ->
        {:error, {:malformed, intent}}

      not valid_due_at?(Map.get(intent, :due_at)) ->
        {:error, {:malformed, intent}}

      true ->
        {:ok, %{id: id, want: want, due_at: Map.get(intent, :due_at)}}
    end
  end

  defp normalize_intent(other), do: {:error, {:malformed, other}}

  defp valid_due_at?(nil), do: true
  defp valid_due_at?(due_at) when is_integer(due_at), do: true
  defp valid_due_at?(_), do: false
end
