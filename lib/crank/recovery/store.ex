defmodule Crank.Recovery.Store do
  @moduledoc """
  One atomic compare-and-set of a machine image plus its live pending list.

  This is the durability port. Telemetry is observation, not this port.
  `Crank.Journal` is a process-local fired-marker, not this port.

  Live `Crank.turn/2` does not go through the store. The shell computes a
  snapshot and the complete ordered live pending list, then `commit/5`.
  Dispatch happens after a successful commit. `load/2` is for restart.

  `expected_version` is `0` for a machine that has never been stored.

  `validate/3` is the single gate for snapshot plus pending. `commit/5`
  and `load/2` both run it. Invalid input does not raise: it returns
  `{:error, {:invalid_pending, _}}`, `{:error, {:invalid_snapshot, _}}`,
  `{:error, {:invalid_id, _}}`, `{:error, {:invalid_version, _}}`, or a
  portable-term tag (`{:runtime_handle, _, _}`, `{:improper_list, _, _}`)
  and does not write. A backend object that is not
  `{id, version, snapshot, pending}` is `{:error, {:invalid_row, row}}`
  from the backend; `load/2` does not raise on it. Extra snapshot keys
  are rejected, not dropped. The whole row is portable: `machine_id`,
  snapshot state/memory/off reason, and every persisted want payload
  reject pid, port, ref, and fun. Snapshot shape is
  `Crank.Snapshot.Payload` (atom module, no callback loading).
  `expected_version` is an integer `>= 0`; a loaded version must be an
  integer `> 0`. Durable `{:send, dest, _}` dests are registered names
  (`atom` or `{atom, node}`), never a raw pid. The backend stores the
  validated pair; it does not reduce a delta. A `nil` store is
  `{:error, :no_store}`.
  """

  alias Crank.Journal
  alias Crank.Persistence.Term
  alias Crank.Snapshot.Payload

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
  A want the shell can dispatch. `{:cancel, name}` is an operator on the
  live set, not a stored intent.
  """
  @type dispatchable_want ::
          {:after, non_neg_integer(), event :: term()}
          | {:after, name :: term(), non_neg_integer(), event :: term()}
          | {:send, dest :: atom() | {atom(), node()}, message :: term()}
          | {:telemetry, event_name :: [atom(), ...], measurements :: map(), metadata :: map()}
          | {:next, event :: term()}

  @typedoc """
  How recovery treats a live intent.

  Timeouts (`{:after, ...}`) and `{:next, _}` are `:on_transition`: they
  stay pending until a later event CAS omits them. Immediate
  `{:send, ...}` and `{:telemetry, ...}` are `:at_least_once` or
  `:at_most_once` as the planner set them.
  """
  @type delivery :: :at_least_once | :at_most_once | :on_transition

  @typedoc """
  One live declared effect. The stored list is the live set: completed and
  canceled ids are omitted, not stored with a status. Exact keys: `id`,
  `want`, `due_at`, `delivery`. Extra keys (including `status`) are malformed.

  `id` is `{machine_id, visit, Journal.digest(want)}` with `visit` an integer
  in `0..snapshot.visit_seq` and `machine_id` the row key (`===`).
  """
  @type intent :: %{
          id: Journal.effect_id(),
          want: dispatchable_want(),
          due_at: integer() | nil,
          delivery: delivery()
        }

  @typedoc """
  Why `commit/5` or `load/2` rejected a pending list. A rejected commit
  leaves the stored row unchanged.

  `{:malformed, term}` is a non-list or an entry that is not exactly
  `%{id, want, due_at, delivery}` with a dispatchable want, a legal `due_at`
  (`integer` for `{:after, ...}`, `nil` otherwise), and a legal `delivery`
  matching the want class (`:on_transition` for timeouts and `{:next, _}`;
  `:at_least_once` or `:at_most_once` for send and telemetry). Extra keys,
  including `status`, are malformed. `{:cancel, name}` is malformed.
  An off snapshot (`engine {:off, _}`) may keep only immediate send and
  user telemetry; a timer or `{:next, _}` is malformed.
  `{:duplicate, id}` is a second entry whose `id` matches an earlier one
  by `===`. `{:duplicate_timer, :anonymous | name}` is a second live
  anonymous `{:after, ms, event}` or a second named `{:after, name, ...}`
  whose name matches an earlier one by `===` (`1` and `1.0` are distinct).
  """
  @type pending_error ::
          {:malformed, term()}
          | {:duplicate, term()}
          | {:duplicate_timer, term()}
          | {:runtime_handle, [term()], term()}
          | {:improper_list, [term()], term()}

  @typedoc """
  Why `validate/3` rejected a row. Used as the `{:error, reason}` of both
  `commit/5` and `load/2`.
  """
  @type row_error ::
          {:invalid_pending, pending_error()}
          | {:invalid_snapshot, term()}
          | {:invalid_id, term()}
          | {:invalid_version, term()}
          | {:invalid_module, term()}
          | {:invalid_visit, term()}
          | {:invalid_engine, term()}
          | {:runtime_handle, [term()], term()}
          | {:improper_list, [term()], term()}

  @type t :: struct()

  @intent_keys [:id, :want, :due_at, :delivery]

  @callback load(t(), machine_id()) ::
              :not_found
              | {:ok, version(), snapshot(), [intent()]}
              | {:error, term()}

  @callback commit(t(), machine_id(), version(), snapshot(), [intent()]) ::
              {:ok, version()} | {:error, :conflict} | {:error, term()}

  @doc """
  Loads the last committed image and remaining pending intents.

  Pending is the same schema as `commit/5`. A corrupt row is
  `{:error, reason}` with the `validate/3` vocabulary, not `{:ok, ...}`.
  Stored version must be an integer `> 0` or load is
  `{:error, {:invalid_version, version}}`. A backend object that is not
  `{id, version, snapshot, pending}` is `{:error, {:invalid_row, row}}`;
  `load/2` does not raise on it.
  """
  @spec load(t() | nil, machine_id()) ::
          :not_found
          | {:ok, version(), snapshot(), [intent()]}
          | {:error, :no_store | row_error() | {:invalid_row, term()} | term()}
  def load(nil, _id), do: {:error, :no_store}

  def load(%mod{} = store, id) do
    case Term.portable(id, [:machine_id]) do
      :ok ->
        case mod.load(store, id) do
          {:ok, version, snapshot, pending} ->
            load_row(id, version, snapshot, pending)

          other ->
            other
        end

      {:error, reason} ->
        {:error, {:invalid_id, reason}}
    end
  end

  @doc """
  Atomically replaces the image and the complete ordered live pending list.

  `expected_version` must match the stored version (`0` if `:not_found`).
  Success returns the new version (`expected_version + 1`).

  `next_pending` is the full live set in declaration order, not a delta.
  Invalid snapshot, pending, or version is `{:error, reason}` and does not
  call the backend.
  """
  @spec commit(t() | nil, machine_id(), term(), snapshot(), term()) ::
          {:ok, version()}
          | {:error, :conflict | :no_store | row_error()}
  def commit(nil, _id, _expected, _snapshot, _next_pending), do: {:error, :no_store}

  def commit(%mod{} = store, id, expected, snapshot, next_pending)
      when is_integer(expected) and expected >= 0 do
    case validate(id, snapshot, next_pending) do
      {:ok, snapshot, pending} ->
        mod.commit(store, id, expected, snapshot, pending)

      {:error, _reason} = error ->
        error
    end
  end

  def commit(%_{} = _store, _id, expected, _snapshot, _next_pending) do
    {:error, {:invalid_version, expected}}
  end

  @doc """
  Accepts the canonical current projection (`Crank.snapshot/1`):
  `module, state, memory, visit_seq, engine`. `Crank.Snapshot` is the
  versioned codec (Store B), not this gate.
  Extra keys and runtime handles are rejected. Raises `ArgumentError`
  when `Crank.Snapshot.Payload.validate/1` fails. Does not inspect
  pending. Prefer `validate/3` on the Store commit/load path.
  """
  @spec snapshot!(map()) :: snapshot()
  def snapshot!(snapshot) do
    case Payload.validate(snapshot) do
      {:ok, payload} ->
        payload

      {:error, _reason} ->
        raise ArgumentError,
              "Recovery.Store snapshot requires exact keys module, state, memory, visit_seq (>= 0), and engine :running | {:off, term()} with no runtime handles, got: #{inspect(snapshot)}"
    end
  end

  @doc """
  Single gate for a stored row: canonical snapshot plus live pending.

  Used by `commit/5` before the backend write and by `load/2` after the
  backend read. Does not raise; invalid input is `{:error, reason}`.
  """
  @spec validate(machine_id(), term(), term()) ::
          {:ok, snapshot(), [intent()]} | {:error, row_error()}
  def validate(machine_id, snapshot, pending) do
    with :ok <- portable_id(machine_id),
         {:ok, snapshot} <- snapshot_envelope(snapshot),
         {:ok, pending} <- validate_pending(machine_id, snapshot, pending),
         :ok <- Term.portable(pending, [:pending]) do
      {:ok, snapshot, pending}
    end
  end

  defp load_row(id, version, snapshot, pending) do
    if valid_load_version?(version) do
      case validate(id, snapshot, pending) do
        {:ok, snapshot, pending} -> {:ok, version, snapshot, pending}
        {:error, _reason} = error -> error
      end
    else
      {:error, {:invalid_version, version}}
    end
  end

  defp valid_load_version?(version) when is_integer(version) and version > 0, do: true
  defp valid_load_version?(_version), do: false

  defp portable_id(id) do
    case Term.portable(id, [:machine_id]) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_id, reason}}
    end
  end

  defp snapshot_envelope(snapshot) do
    case Payload.validate(snapshot) do
      {:ok, payload} ->
        {:ok, payload}

      {:error, {:runtime_handle, _, _}} = error ->
        error

      {:error, {:improper_list, _, _}} = error ->
        error

      {:error, _reason} ->
        {:error, {:invalid_snapshot, snapshot}}
    end
  end

  # MapSet membership is `=:=` (`===`): `1` and `1.0` are distinct ids and names.
  defp validate_pending(machine_id, snapshot, pending) when is_list(pending) do
    reduce_pending(pending, machine_id, snapshot, {[], MapSet.new(), false, MapSet.new()}, 0)
  end

  defp validate_pending(_machine_id, _snapshot, other) do
    {:error, {:invalid_pending, {:malformed, other}}}
  end

  defp reduce_pending([], _machine_id, _snapshot, acc, _index) do
    finish_pending({:ok, acc})
  end

  defp reduce_pending([intent | tail], machine_id, snapshot, acc, index) do
    case take_intent(intent, {:ok, acc}, machine_id, snapshot) do
      {:cont, {:ok, next}} ->
        reduce_pending(tail, machine_id, snapshot, next, index + 1)

      {:halt, {:error, reason}} ->
        {:error, reason}
    end
  end

  defp reduce_pending(improper, _machine_id, _snapshot, _acc, index) do
    {:error, {:improper_list, [:pending, {:tail, index}], improper}}
  end

  defp take_intent(intent, {:ok, acc}, machine_id, snapshot) do
    case normalize_intent(intent, machine_id, snapshot) do
      {:ok, normalized} ->
        remember_intent(normalized, acc)

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp remember_intent(%{id: id, want: want} = intent, {acc, seen, anon?, names}) do
    cond do
      MapSet.member?(seen, id) ->
        {:halt, {:error, {:invalid_pending, {:duplicate, id}}}}

      anonymous_timeout?(want) and anon? ->
        {:halt, {:error, {:invalid_pending, {:duplicate_timer, :anonymous}}}}

      named_timeout?(want) and MapSet.member?(names, timeout_name(want)) ->
        {:halt, {:error, {:invalid_pending, {:duplicate_timer, timeout_name(want)}}}}

      true ->
        {:cont,
         {:ok,
          {[intent | acc], MapSet.put(seen, id), anon? or anonymous_timeout?(want),
           remember_timer_name(names, want)}}}
    end
  end

  defp remember_timer_name(names, want) do
    if named_timeout?(want), do: MapSet.put(names, timeout_name(want)), else: names
  end

  defp finish_pending({:ok, {acc, _seen, _anon, _names}}), do: {:ok, Enum.reverse(acc)}

  defp normalize_intent(
         %{id: id, want: want, due_at: due_at, delivery: delivery} = intent,
         machine_id,
         snapshot
       ) do
    extras = Map.drop(intent, @intent_keys)

    cond do
      map_size(extras) > 0 ->
        {:error, {:invalid_pending, {:malformed, intent}}}

      not dispatchable_want?(want) ->
        {:error, {:invalid_pending, {:malformed, intent}}}

      not valid_due_at?(want, due_at) ->
        {:error, {:invalid_pending, {:malformed, intent}}}

      not valid_delivery?(want, delivery) ->
        {:error, {:invalid_pending, {:malformed, intent}}}

      not valid_effect_id?(machine_id, snapshot.visit_seq, want, id) ->
        {:error, {:invalid_id, intent}}

      off_violation?(snapshot.engine, want) ->
        {:error, {:invalid_pending, {:malformed, intent}}}

      true ->
        {:ok, %{id: id, want: want, due_at: due_at, delivery: delivery}}
    end
  end

  defp normalize_intent(other, _machine_id, _snapshot) do
    {:error, {:invalid_pending, {:malformed, other}}}
  end

  defp valid_effect_id?(machine_id, visit_seq, want, id) do
    case id do
      {intent_machine, visit, digest} ->
        intent_machine === machine_id and is_integer(visit) and visit >= 0 and
          visit <= visit_seq and digest === Journal.digest(want)

      _other ->
        false
    end
  end

  defp off_violation?({:off, _reason}, want), do: not immediate_user_effect?(want)
  defp off_violation?(:running, _want), do: false

  defp immediate_user_effect?({:send, _dest, _message}), do: true
  defp immediate_user_effect?({:telemetry, _name, _measurements, _metadata}), do: true
  defp immediate_user_effect?(_want), do: false

  defp dispatchable_want?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true

  defp dispatchable_want?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true

  defp dispatchable_want?({:send, dest, _message}), do: valid_send_dest?(dest)

  defp dispatchable_want?({:telemetry, name, measurements, metadata})
       when is_list(name) and is_map(measurements) and is_map(metadata) do
    atom_list?(name)
  end

  defp dispatchable_want?({:next, _event}), do: true
  defp dispatchable_want?(_), do: false

  defp valid_send_dest?(dest) when is_atom(dest), do: true
  defp valid_send_dest?({name, n}) when is_atom(name) and is_atom(n), do: true
  defp valid_send_dest?(_dest), do: false

  # Nonempty proper list of atoms. `Enum.all?([])` is true, but
  # `:telemetry.execute([], %{}, %{})` is a FunctionClauseError.
  defp atom_list?([head | tail]) when is_atom(head), do: proper_atom_tail?(tail)
  defp atom_list?(_name), do: false

  defp proper_atom_tail?([]), do: true
  defp proper_atom_tail?([head | tail]) when is_atom(head), do: proper_atom_tail?(tail)
  defp proper_atom_tail?(_other), do: false

  defp valid_due_at?({:after, ms, _event}, due_at) when is_integer(ms) and ms >= 0 do
    is_integer(due_at)
  end

  defp valid_due_at?({:after, _name, ms, _event}, due_at) when is_integer(ms) and ms >= 0 do
    is_integer(due_at)
  end

  defp valid_due_at?(_want, nil), do: true
  defp valid_due_at?(_want, _due_at), do: false

  defp valid_delivery?({:after, ms, _event}, :on_transition)
       when is_integer(ms) and ms >= 0 do
    true
  end

  defp valid_delivery?({:after, _name, ms, _event}, :on_transition)
       when is_integer(ms) and ms >= 0 do
    true
  end

  defp valid_delivery?({:next, _event}, :on_transition), do: true

  defp valid_delivery?({:send, dest, _message}, delivery)
       when delivery in [:at_least_once, :at_most_once] do
    valid_send_dest?(dest)
  end

  defp valid_delivery?({:telemetry, name, measurements, metadata}, delivery)
       when is_list(name) and is_map(measurements) and is_map(metadata) and
              delivery in [:at_least_once, :at_most_once] do
    atom_list?(name)
  end

  defp valid_delivery?(_want, _delivery), do: false

  defp anonymous_timeout?({:after, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp anonymous_timeout?(_want), do: false

  defp named_timeout?({:after, _name, ms, _event}) when is_integer(ms) and ms >= 0, do: true
  defp named_timeout?(_want), do: false

  defp timeout_name({:after, name, ms, _event}) when is_integer(ms) and ms >= 0, do: name
end
