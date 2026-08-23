defmodule Crank do
  @moduledoc """
  A Moore-style state machine as pure data. Same module works in two modes:
  `Crank.turn/2` advances a `%Crank{}` struct with no process; `Crank.Server`
  runs the same callbacks inside `:gen_statem`. See the README for the guide.
  """

  use Boundary,
    type: :relaxed,
    deps: [],
    exports: [
      Application,
      BoundaryIntegration,
      {Check, []},
      Clock,
      Clock.Manual,
      Clock.Native,
      Domain.Pure,
      Errors,
      Errors.Catalog,
      Errors.Violation,
      Journal,
      Journal.ETS,
      Persistence.Term,
      PropertyTest,
      PurityTrace,
      Snapshot,
      Snapshot.Payload,
      Snapshot.Plain,
      StoppedError,
      Suppressions,
      Transitions,
      Turns,
      Typing,
      Wants
    ]

  alias Crank.Domain.Pure
  alias Crank.Typing

  @typedoc "A machine. Six fields: `module`, `state`, `memory`, `wants`, `engine`, `visit_seq`."
  @type t :: %__MODULE__{
          module: module(),
          state: term(),
          memory: term(),
          wants: [want()],
          engine: :running | {:off, term()},
          visit_seq: non_neg_integer()
        }

  @typedoc "A side effect a state declares on entry. Interpreted by `Crank.Server`; inert data in pure mode."
  @type want ::
          {:after, non_neg_integer(), event :: term()}
          | {:after, name :: term(), non_neg_integer(), event :: term()}
          | {:cancel, name :: term()}
          | {:send, dest :: pid() | atom() | {atom(), node()}, message :: term()}
          | {:telemetry, event_name :: [atom()], measurements :: map(), metadata :: map()}
          | {:next, event :: term()}

  @typedoc "What `c:turn/3` returns. Pure state computation; no effects."
  @type turn_result ::
          {:next, new_state :: term(), new_memory :: term()}
          | {:stay, new_memory :: term()}
          | :stay
          | {:stop, reason :: term(), new_memory :: term()}

  @typedoc """
  A portable snapshot: module, state, memory, visit sequence, and engine.
  Plain map, serializable. `visit_seq` omitted from pre-visit-seq maps loads
  as `0`. `engine` omitted from pre-engine maps loads as `:running`.
  """
  @type snapshot :: %{
          module: module(),
          state: term(),
          memory: term(),
          visit_seq: non_neg_integer(),
          engine: :running | {:off, term()}
        }

  @typedoc """
  Domain resume input. `visit_seq` and `engine` may be omitted on maps
  written before those keys existed. Shell `pending` is not a domain key.
  """
  @type resume_snapshot :: %{
          required(:module) => module(),
          required(:state) => term(),
          required(:memory) => term(),
          optional(:visit_seq) => non_neg_integer(),
          optional(:engine) => :running | {:off, term()}
        }

  defstruct [:module, :state, :memory, wants: [], engine: :running, visit_seq: 0]

  # ──────────────────────────────────────────────────────────────────────────
  # Behaviour callbacks
  # ──────────────────────────────────────────────────────────────────────────

  @doc "Starts the machine. Called once by `instantiate/2` / `new/2`. Returns the initial state and memory."
  @callback start(args :: term()) ::
              {:ok, state :: term(), memory :: term()}
              | {:stop, reason :: term()}

  @doc "Transitions the machine. Pure: returns where to go next, never effects."
  @callback turn(event :: term(), state :: term(), memory :: term()) :: turn_result()

  @doc """
  Declares what the state wants on arrival. Must be pure and total — raising
  inside `wants/2` crashes the process. Optional; defaults to `[]`.

  Want types:

  - `{:after, ms, event}` — anonymous state timeout. Fires `event` after `ms`
    milliseconds if the state hasn't changed. Auto-cancels on state-value change.
    Only one anonymous state timeout per state; setting a new one replaces any
    pending.
  - `{:after, name, ms, event}` — named generic timeout. Multiple concurrent
    named timeouts are allowed. Not auto-cancelled on state change; cancel
    explicitly with `{:cancel, name}`.
  - `{:cancel, name}` — cancel a named timeout. No-op if no such timer runs.
  - `{:next, event}` — inject an internal event, processed before any queued
    external event. Use for decomposing one logical transition into two steps.
    **Not** for multi-step workflow orchestration — that belongs in a separate
    Crank module acting as a saga between aggregates.
  - `{:send, dest, message}` — send `message` to `dest` (pid or registered
    name). Fire-and-forget; no delivery verification, no retry. Fires
    synchronously during action-list construction, before the state transition
    commits. Prefer registered names over raw pids for testability.
  - `{:telemetry, event_name, measurements, metadata}` — emit a telemetry
    event.
  """
  @callback wants(state :: term(), memory :: term()) :: [want()]

  @doc """
  Projects the machine for outside observers. Called by `reading/1` and by
  `Crank.Server.turn/2` to form the reply. Optional; defaults to returning
  the raw state.

  Must be pure and total. Raising inside `reading/2` during a `Crank.Server.turn/2`
  call crashes the gen_statem mid-transition — the caller sees an exit and the
  supervisor restarts. Treat this callback as part of the error kernel.
  """
  @callback reading(state :: term(), memory :: term()) :: term()

  @doc """
  Declares the machine's transitions as data. Optional.

  Each entry is `{state, event_pattern, next_state}` with plain terms (no
  structs required to read the table). Event patterns are atoms, literals, or
  tuples using `:_` as a wildcard (`{:coin, :_}`). Declared-versus-actual
  consistency is enforced by `Crank.Transitions.assert_consistent/2`, not by
  the compiler.
  """
  @callback transitions() :: [Crank.Transitions.entry()]

  @optional_callbacks wants: 2, reading: 2, transitions: 0

  # ──────────────────────────────────────────────────────────────────────────
  # Using macro — domain marker, Boundary tag, purity and typing hooks
  # ──────────────────────────────────────────────────────────────────────────

  defmacro __using__(opts) do
    # `:runtime`: an FSM runs inside Crank and legitimately calls its runtime
    # API (`Crank.Turns`, `Crank.Wants`, the `%Crank{}` struct). A pure helper
    # does not, so `Crank.Domain.Pure` defaults to a compile-time grant.
    boundary_opts = Pure.build_boundary_opts(opts, :runtime)

    states = expand_states(Keyword.get(opts, :states), __CALLER__)
    memory_struct = expand_alias(Keyword.get(opts, :memory), __CALLER__)

    state_type_ast = Typing.build_state_type(states)
    memory_type_ast = Typing.build_memory_type(memory_struct)
    state_union_attr_ast = Typing.build_state_union_attribute(states)
    memory_module_attr_ast = Typing.build_memory_module_attribute(memory_struct)

    quote location: :keep do
      @behaviour Crank

      # Persistent marker (Mix.Tasks.Compile.Crank reads this via
      # `module.__info__(:attributes)`) so the topology post-processor
      # can identify Crank-domain modules and emit `CRANK_DEP_002` for
      # references into unclassified first-party helpers.
      #
      # `accumulate: true` makes the marker tamper-resistant: a later
      # `@__crank_domain__ false` (deliberate or accidental) adds to
      # the list rather than replacing the `true` we set here.
      # Detection logic asks "is `true` anywhere in the list?", so
      # the marker can only be added, never removed.
      Module.register_attribute(__MODULE__, :__crank_domain__, accumulate: true, persist: true)
      @__crank_domain__ true

      # Topology layer (Phase 1.4): tag this module as a `:domain` Boundary
      # so the post-compile graph check (via `Mix.Tasks.Compile.Crank` →
      # Boundary) rejects cross-boundary references to infrastructure modules.
      # See `Crank.Domain.Pure` for the parallel marker for non-FSM helpers.
      use Boundary, unquote(boundary_opts)

      # Compile-time purity enforcement: capture turn/3 clause bodies as they
      # are defined, then walk them in @before_compile to flag impure calls.
      # Suppression honours # crank-allow: comments per Crank.Suppressions.
      @on_definition Crank.Check.CompileTime
      @before_compile Crank.Check.CompileTime
      Module.register_attribute(__MODULE__, :__crank_turn_bodies__, accumulate: false)

      # Typing layer (Phase 1.7): when `states:` and/or `memory:` are passed,
      # generate the corresponding typespecs and register an additional
      # @before_compile hook that validates turn/3 returns against the
      # declared state union (CRANK_TYPE_003).
      Module.register_attribute(__MODULE__, :__crank_state_union__, accumulate: false)
      Module.register_attribute(__MODULE__, :__crank_memory_module__, accumulate: false)
      unquote(state_union_attr_ast)
      unquote(memory_module_attr_ast)
      unquote(state_type_ast)
      unquote(memory_type_ast)
      @before_compile Crank.Typing
    end
  end

  # Expand `:states` opt — accepts either a list of alias ASTs (from quoted
  # `[Idle, Active]`) or a list of atom modules; returns a list of resolved
  # module atoms. Returns nil when input is nil.
  defp expand_states(nil, _caller), do: nil
  defp expand_states([], _caller), do: []

  defp expand_states(states, caller) when is_list(states) do
    Enum.map(states, &expand_alias(&1, caller))
  end

  defp expand_alias(nil, _caller), do: nil

  defp expand_alias(atom, _caller) when is_atom(atom), do: atom

  defp expand_alias({:__aliases__, _, _} = alias_ast, caller) do
    Macro.expand(alias_ast, caller)
  end

  defp expand_alias(other, _caller), do: other

  # ──────────────────────────────────────────────────────────────────────────
  # Public API
  # ──────────────────────────────────────────────────────────────────────────

  @typedoc """
  Why `instantiate/2` could not build a machine. Callback raise, throw, and
  exit from `start/1` or initial `wants/2` are not classified here; they
  propagate as the callback raised them.
  """
  @type instantiate_error ::
          {:module_unavailable, module(), term()}
          | {:missing_callback, module(), atom(), arity()}
          | {:invalid_start_result, term()}

  @typedoc """
  Result of building a `%Crank{}` from `c:start/1` without raising on ordinary
  start outcomes.
  """
  @type instantiate_result ::
          {:ok, t()}
          | {:stop, term()}
          | {:error, instantiate_error()}

  @doc """
  Builds a `%Crank{}` from `c:start/1`.

  Returns `{:ok, machine}` on success, `{:stop, reason}` when `start/1`
  returns that tuple, or `{:error, reason}` when the module cannot be used
  as a machine. Raised, thrown, or exited callbacks from `start/1` or
  initial `wants/2` are not wrapped.

  `new/2` is the raising form of the same constructor. `Crank.Server`
  uses this function on start.
  """
  @spec instantiate(module(), term()) :: instantiate_result()
  def instantiate(module, args \\ []) do
    case classify_module(module) do
      :ok ->
        case module.start(args) do
          {:ok, state, memory} ->
            {:ok,
             %__MODULE__{
               module: module,
               state: state,
               memory: memory,
               wants: wants_for(module, state, memory)
             }}

          {:stop, reason} ->
            {:stop, reason}

          other ->
            {:error, {:invalid_start_result, other}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Creates a new machine. Calls `c:start/1`, fires `c:wants/2` for the initial state.

      iex> Crank.Examples.Door |> Crank.new() |> Map.get(:state)
      :locked
  """
  @spec new(module(), term()) :: t()
  def new(module, args \\ []) do
    case instantiate(module, args) do
      {:ok, machine} ->
        machine

      {:stop, reason} ->
        raise ArgumentError,
              "#{inspect(module)}.start/1 returned {:stop, #{inspect(reason)}}"

      {:error, {:invalid_start_result, other}} ->
        raise ArgumentError,
              "#{inspect(module)}.start/1 returned invalid result: #{inspect(other)}"

      {:error, {:missing_callback, ^module, function, arity}} ->
        raise ArgumentError,
              "#{inspect(module)} does not implement the Crank behaviour (missing #{function}/#{arity})"

      {:error, {:module_unavailable, ^module, reason}} ->
        raise ArgumentError,
              "#{inspect(module)} cannot be loaded (#{inspect(reason)})"
    end
  end

  @doc """
  Advances the machine by one event. Returns a new `%Crank{}`.

      iex> Crank.Examples.Door |> Crank.new() |> Crank.turn(:unlock) |> Map.get(:state)
      :unlocked
  """
  @spec turn(t(), event :: term()) :: t()
  def turn(%__MODULE__{engine: {:off, reason}} = machine, event) do
    raise Crank.StoppedError,
      module: machine.module,
      state: machine.state,
      event: event,
      reason: reason
  end

  def turn(%__MODULE__{} = machine, event) do
    machine.module.turn(event, machine.state, machine.memory)
    |> apply_turn(machine)
  end

  @doc """
  Like `turn/2`, but raises if the transition stops the machine.

      iex> Crank.Examples.Door |> Crank.new() |> Crank.turn!(:unlock) |> Map.get(:state)
      :unlocked
  """
  @spec turn!(t(), event :: term()) :: t()
  def turn!(%__MODULE__{} = machine, event) do
    case turn(machine, event) do
      %__MODULE__{engine: {:off, reason}} = stopped ->
        raise Crank.StoppedError,
          module: stopped.module,
          state: stopped.state,
          event: event,
          reason: reason

      running ->
        running
    end
  end

  @doc """
  Returns `true` if the machine would handle this event in its current state.
  Stopped machines always return `false`.

      iex> machine = Crank.new(Crank.Examples.Door)
      iex> Crank.can_turn?(machine, :unlock)
      true
      iex> Crank.can_turn?(machine, :open)
      false
  """
  @spec can_turn?(t(), event :: term()) :: boolean()
  def can_turn?(%__MODULE__{engine: {:off, _}}, _event), do: false

  def can_turn?(%__MODULE__{module: module, state: state, memory: memory}, event) do
    module.turn(event, state, memory)
    true
  rescue
    e in FunctionClauseError ->
      # Only a FCE raised from `module.turn/3` itself counts as "cannot turn."
      # A FCE from a helper called by turn/3 is a genuine bug; reraise it.
      if e.module == module and e.function == :turn and e.arity == 3 do
        false
      else
        reraise e, __STACKTRACE__
      end
  end

  @doc "Asserts the machine would handle this event. Raises `FunctionClauseError` if not."
  @spec can_turn!(t(), event :: term()) :: :ok
  def can_turn!(%__MODULE__{} = machine, event) do
    if can_turn?(machine, event) do
      :ok
    else
      raise FunctionClauseError,
        module: machine.module,
        function: :turn,
        arity: 3
    end
  end

  @doc """
  Returns the machine's current reading — the projection of `(state, memory)`
  declared by `c:reading/2`. Defaults to the raw state if the callback is
  not implemented.

      iex> Crank.Examples.Door |> Crank.new() |> Crank.reading()
      :locked
  """
  @spec reading(t()) :: term()
  def reading(%__MODULE__{module: module, state: state, memory: memory}) do
    if function_exported?(module, :reading, 2) do
      module.reading(state, memory)
    else
      state
    end
  end

  @doc """
  Captures a snapshot of the machine: module, state, memory, visit sequence,
  and engine. Plain map, serializable, portable across `from_snapshot`-style
  rebuilds. Wants are omitted: they are recomputed on hydrate.

      iex> machine = Crank.Examples.Door |> Crank.new() |> Crank.turn(:unlock)
      iex> Crank.snapshot(machine)
      %{module: Crank.Examples.Door, state: :unlocked, memory: %{}, visit_seq: 1, engine: :running}
  """
  @spec snapshot(t()) :: snapshot()
  def snapshot(%__MODULE__{} = machine) do
    %{
      module: machine.module,
      state: machine.state,
      memory: machine.memory,
      visit_seq: machine.visit_seq,
      engine: machine.engine
    }
  end

  @doc """
  Rebuilds a machine from a snapshot. Does not call `c:start/1` — the
  machine is resuming, not entering. Populates the `wants` cache (the
  invariant) but executes nothing. Pure: no clock, telemetry, or IO.
  Process-shell resume telemetry lives on `Crank.Server.resume/2`.

  A snapshot written before `visit_seq` existed loads with `visit_seq: 0`.
  A snapshot written before `engine` existed loads with `engine: :running`.

      iex> snap = %{module: Crank.Examples.Door, state: :unlocked, memory: %{}}
      iex> Crank.resume(snap).state
      :unlocked
  """
  @spec resume(resume_snapshot()) :: t()
  def resume(%{module: _module, state: _state, memory: _memory} = snap) do
    hydrate(snap)
  end

  def resume(other) do
    raise ArgumentError,
          "Crank.resume/1 expected a snapshot map with :module, :state, :memory keys, got: #{inspect(other)}"
  end

  @doc """
  Rebuilds a machine by folding `events` through `turn/2`.

  This is the blessed event-sourcing fold: the same function you would have
  written as `Enum.reduce(events, Crank.new(module), &Crank.turn/2)`. It is
  pure. It fires nothing. Replaying the same events twice yields identical
  machines, including `visit_seq`.

  Options:

    * `:start` — args passed to `c:start/1` when no `:from` snapshot is given.
      Defaults to `[]`.
    * `:from` — a snapshot to hydrate instead of calling `c:start/1`. The
      snapshot's module must match `module`. Replay of the event tail after
      a snapshot is the production recovery shape: load the snapshot, replay
      events that happened after it, and hand `Crank.Journal` the same
      boundary so replayed visits are suppressed.

      iex> m1 = Crank.replay(Crank.Examples.Door, [:unlock, :open])
      iex> m2 = Crank.replay(Crank.Examples.Door, [:unlock, :open])
      iex> {m1.state, m1.visit_seq} == {m2.state, m2.visit_seq}
      true
  """
  @spec replay(module(), [term()], keyword()) :: t()
  def replay(module, events, opts \\ []) when is_list(events) and is_list(opts) do
    machine =
      case Keyword.fetch(opts, :from) do
        {:ok, snap} ->
          hydrated = hydrate(snap)

          if hydrated.module != module do
            raise ArgumentError,
                  "Crank.replay/3 :from snapshot module #{inspect(hydrated.module)} " <>
                    "does not match #{inspect(module)}"
          end

          hydrated

        :error ->
          new(module, Keyword.get(opts, :start, []))
      end

    Enum.reduce(events, machine, &turn(&2, &1))
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Private
  # ──────────────────────────────────────────────────────────────────────────

  defp apply_turn({:next, state, memory}, machine) do
    %{
      machine
      | state: state,
        memory: memory,
        visit_seq: machine.visit_seq + 1,
        wants: wants_for(machine.module, state, memory)
    }
  end

  defp apply_turn({:stay, memory}, machine) do
    %{machine | memory: memory, wants: wants_for(machine.module, machine.state, memory)}
  end

  defp apply_turn(:stay, machine) do
    %{machine | wants: wants_for(machine.module, machine.state, machine.memory)}
  end

  defp apply_turn({:stop, reason, memory}, machine) do
    %{
      machine
      | memory: memory,
        engine: {:off, reason},
        wants: wants_for(machine.module, machine.state, memory)
    }
  end

  defp apply_turn(invalid, %__MODULE__{module: module, state: state}) do
    raise ArgumentError,
          "#{inspect(module)}.turn/3 in state #{inspect(state)} " <>
            "returned invalid result: #{inspect(invalid)}"
  end

  # Rebuilds a `%Crank{}` from a snapshot. Shared by `resume/1` and `replay/3`.
  defp hydrate(%{module: module, state: state, memory: memory} = snap) do
    validate_module!(module)

    %__MODULE__{
      module: module,
      state: state,
      memory: memory,
      visit_seq: Map.get(snap, :visit_seq, 0),
      engine: Map.get(snap, :engine, :running),
      wants: wants_for(module, state, memory)
    }
  end

  defp wants_for(module, state, memory) do
    if function_exported?(module, :wants, 2),
      do: module.wants(state, memory),
      else: []
  end

  defp classify_module(module) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        cond do
          not function_exported?(module, :turn, 3) ->
            {:error, {:missing_callback, module, :turn, 3}}

          not function_exported?(module, :start, 1) ->
            {:error, {:missing_callback, module, :start, 1}}

          true ->
            :ok
        end

      {:error, reason} ->
        {:error, {:module_unavailable, module, reason}}
    end
  end

  defp validate_module!(module) do
    case classify_module(module) do
      :ok ->
        :ok

      {:error, {:module_unavailable, module, reason}} ->
        raise ArgumentError,
              "#{inspect(module)} cannot be loaded (#{inspect(reason)})"

      {:error, {:missing_callback, module, function, arity}} ->
        raise ArgumentError,
              "#{inspect(module)} does not implement the Crank behaviour (missing #{function}/#{arity})"
    end
  end
end
