defmodule Crank.Journal do
  @moduledoc """
  Process-local fired-marker for wants. Records which effects have already
  fired so a restarted `Crank.Server` in the *same* runtime can skip them.

  This is not an outbox and not a durability port. It has no pending-intent
  set, no compare-and-set, and no snapshot. Crash-safe recovery is
  `Crank.Recovery.Store`.

  Effect identity is `{machine_id, visit_seq, digest(want)}`. `visit_seq` is
  incremented in the pure core on every `:next`, so replaying the same event
  list reproduces the same identities. A later genuine re-entry of the same
  state is a new visit and SHOULD fire; a replayed visit is the same identity
  and must not.

  If a single visit declares two identical wants, their identities collide.
  That is a caller error: `assert_unique_wants!/1` raises.

  Completions enter the machine as ordinary events. The recommended
  convention is `{:done, effect_id, result}`; the core does not require it.

  The library does not choose a durable store. This behaviour is the
  contract; `Crank.Journal.ETS` is the in-memory reference implementation.
  """

  @typedoc "Caller-chosen identity for one running machine. Stable across restarts."
  @type machine_id :: term()

  @typedoc "Deterministic digest of one want term."
  @type digest :: binary()

  @typedoc "Identity of one effect: who, which visit, which want."
  @type effect_id :: {machine_id(), non_neg_integer(), digest()}

  @typedoc "A journal implementation. Concrete structs, dispatched by module."
  @type t :: struct()

  @callback record_fired(t(), effect_id()) :: t() | :ok
  @callback fired?(t(), effect_id()) :: boolean()
  @callback put_deadline(t(), effect_id(), integer()) :: t() | :ok
  @callback get_deadline(t(), effect_id()) :: {:ok, integer()} | :error
  @callback prune_through(t(), machine_id(), non_neg_integer()) :: t() | :ok
  @callback delete_deadline(t(), effect_id()) :: t() | :ok

  @optional_callbacks prune_through: 3, put_deadline: 3, get_deadline: 2, delete_deadline: 2

  @doc """
  Deterministic digest of a want term. Uses `:erlang.term_to_binary/2` with
  `[:deterministic]` so the same want hashes the same across processes and
  restarts (unlike `:erlang.phash2/1`).
  """
  @spec digest(term()) :: digest()
  def digest(want) do
    :erlang.term_to_binary(want, [:deterministic])
  end

  @doc "Builds the effect identity for `want` at `visit_seq` on `machine_id`."
  @spec effect_id(machine_id(), non_neg_integer(), term()) :: effect_id()
  def effect_id(machine_id, visit_seq, want)
      when is_integer(visit_seq) and visit_seq >= 0 do
    {machine_id, visit_seq, digest(want)}
  end

  @doc """
  Raises if `wants` contains two identical terms. Identical wants in one
  visit collapse to one identity, so a legitimate double-declaration would
  silently drop an effect. Fail loud instead.
  """
  @spec assert_unique_wants!([Crank.want()]) :: :ok
  def assert_unique_wants!(wants) when is_list(wants) do
    digests = Enum.map(wants, &digest/1)

    if length(digests) != MapSet.size(MapSet.new(digests)) do
      raise ArgumentError,
            "duplicate wants in a single visit: each want must be unique so " <>
              "effect identity is well-defined, got: #{inspect(wants)}"
    end

    :ok
  end

  @doc "Records that `effect_id` has fired. No-op when `journal` is `nil`."
  @spec record_fired(t() | nil, effect_id()) :: :ok
  def record_fired(nil, _id), do: :ok

  def record_fired(%mod{} = journal, id) do
    _ = mod.record_fired(journal, id)
    :ok
  end

  @doc "Returns whether `effect_id` has already fired. `false` when `journal` is `nil`."
  @spec fired?(t() | nil, effect_id()) :: boolean()
  def fired?(nil, _id), do: false
  def fired?(%mod{} = journal, id), do: mod.fired?(journal, id)

  @doc "Persists a unix-ms deadline for a timeout want. No-op when `journal` is `nil`."
  @spec put_deadline(t() | nil, effect_id(), integer()) :: :ok
  def put_deadline(nil, _id, _deadline), do: :ok

  def put_deadline(%mod{} = journal, id, deadline) do
    if loaded_export?(mod, :put_deadline, 3) do
      _ = mod.put_deadline(journal, id, deadline)
    end

    :ok
  end

  @doc "Reads a persisted deadline. `:error` when `journal` is `nil` or missing."
  @spec get_deadline(t() | nil, effect_id()) :: {:ok, integer()} | :error
  def get_deadline(nil, _id), do: :error

  def get_deadline(%mod{} = journal, id) do
    if loaded_export?(mod, :get_deadline, 2) do
      mod.get_deadline(journal, id)
    else
      :error
    end
  end

  @doc "Drops a persisted deadline. No-op when `journal` is `nil`."
  @spec delete_deadline(t() | nil, effect_id()) :: :ok
  def delete_deadline(nil, _id), do: :ok

  def delete_deadline(%mod{} = journal, id) do
    if loaded_export?(mod, :delete_deadline, 2) do
      _ = mod.delete_deadline(journal, id)
    end

    :ok
  end

  @doc """
  Drops fired-markers and deadlines for visits **strictly before** `visit_seq`
  on `machine_id`. The current visit is kept: snapshot-then-prune of visit `v`
  must not drop `v`'s markers, or resume re-fires that visit. No-op when
  `journal` is `nil` or the impl does not prune.
  """
  @spec prune_through(t() | nil, machine_id(), non_neg_integer()) :: :ok
  def prune_through(nil, _machine_id, _visit_seq), do: :ok

  def prune_through(%mod{} = journal, machine_id, visit_seq) do
    if loaded_export?(mod, :prune_through, 3) do
      _ = mod.prune_through(journal, machine_id, visit_seq)
    end

    :ok
  end

  # `function_exported?/3` is false until the module is loaded.
  defp loaded_export?(mod, fun, arity) do
    Code.ensure_loaded(mod)
    function_exported?(mod, fun, arity)
  end
end
