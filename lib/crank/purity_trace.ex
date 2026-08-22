defmodule Crank.PurityTrace.Coordinator do
  @moduledoc false

  # Serialises every `:trace.*` API call through one process.
  #
  # OTP 27–28's trace API is not thread-safe across concurrent callers:
  # parallel `:trace.session_create/3`, `:trace.function/4`,
  # `:trace.process/4`, and `:trace.session_destroy/1` invocations cause
  # the BEAM to silently drop trace events even though the patterns and
  # process flags appear to be set correctly. Empirically, 100 parallel
  # trace_pure/2 calls without coordination lose ~30% of trace events.
  # Funnelling every API call through this GenServer's serial inbox brings
  # the loss rate to 0%.
  #
  # The coordinator runs the trace operation itself; the user's `fun.()`
  # still executes on the calling task's worker process so the
  # parallelism that matters (the actual computation) is preserved.

  use GenServer

  @name __MODULE__

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: @name)
  end

  @doc "Execute `fun` serially with respect to all other coordinator calls."
  @spec exec((-> term()), timeout()) :: term()
  def exec(fun, timeout \\ 30_000) when is_function(fun, 0) do
    GenServer.call(@name, {:exec, fun}, timeout)
  end

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:exec, fun}, _from, state) do
    {:reply, fun.(), state}
  end
end

defmodule Crank.PurityTrace do
  @moduledoc """
  Runs a function under an isolated OTP 27+ trace session and reports any
  impure calls observed during its execution.

  Unlike the static call-site checks (`Crank.Check.TurnPurity`,
  `Crank.Check.CompileTime`), this module catches **transitive** impurity:
  a `turn/3` clause that delegates to a helper which itself calls a forbidden
  function (e.g. `:rand.uniform/0`, `Repo.insert!/1`, `:ets.lookup/2`).
  Static checks cannot follow user helpers; runtime tracing can.

  ## Usage

      iex> Crank.PurityTrace.trace_pure(fn -> 1 + 1 end)
      {:ok, 2, []}

      iex> {:impurity, [v], _trace} =
      ...>   Crank.PurityTrace.trace_pure(fn -> :rand.uniform() end)
      iex> v.code
      "CRANK_PURITY_007"

  ## Synchronisation barrier

  Each call follows an 8-step protocol that guarantees every call inside
  `fun.()` is observed — the worker is paused until after the trace session
  is fully wired, so there is no observation race:

  1. The worker is spawned in a paused state and immediately blocks in
     `receive`. Only `Process.flag(:max_heap_size, _)` runs before the
     receive — a flag the trace session has not been told about and so does
     not capture.
  2. The caller creates a session-local trace via `:trace.session_create/3`
     so multiple concurrent `trace_pure/2` calls cannot share state.
  3. The caller registers trace patterns for forbidden modules / MFAs.
  4. The caller attaches the session to the worker pid (`[:call, :arity]`).
  5. The caller sends `:start` to the worker. From this point onward,
     every observable call inside `fun.()` is captured.
  6. The caller waits for the worker to exit with a `{:crank_trace_result,
     ...}` exit reason, or for the configured timeout / heap-kill.
  7. The session is destroyed unconditionally in the `after` clause.
  8. The caller folds the trace into a verdict.

  ## Options

    * `:timeout` — wall-clock limit per call; default `1_000`ms. On timeout
      the worker is killed (`Process.exit/2 :kill`) and the call returns
      `{:resource_exhausted, :timeout, partial_trace}`.
    * `:max_heap_size` — process heap cap **in bytes**; default `10_000_000`.
      Translated to BEAM words via `:erlang.system_info(:wordsize)` and set
      with `Process.flag(:max_heap_size, %{size: words, kill: true})`. Heap
      kills surface as `{:resource_exhausted, :heap, partial_trace}`.
    * `:forbidden_modules` — overrides the default trace-pattern list.
      Each entry is either a module atom (catches every call to that module)
      or a `{Module, Function, Arity | :_}` tuple. The default list (see
      `default_forbidden_targets/0`) covers stdlib non-determinism, ambient
      state, code evaluation, atom-table mutation, and `Logger`. It does
      **not** include `:erlang.send`/`spawn` (the runtime worker uses both
      for normal lifecycle) — those are the static layer's territory.
    * `:allow` — programmatic suppression. Each entry is a 4-tuple
      `{Module | :_, Function | :_, Arity | :_, opts}` where `opts` must
      include a non-empty `:reason`. Matching trace events are silenced
      and emit `[:crank, :suppression]` telemetry with `layer: :c`.
    * `:atom_table_check` — opt-in atom-count diff check; default `false`.
      Atom count is VM-global and unreliable under concurrent test runs;
      enable only for sequential property tests.

  ## Returned shapes

      {:ok, result, trace_events}
      {:impurity, [%Crank.Errors.Violation{}, ...], partial_trace}
      {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, partial_trace}

  Trace events are normalised tuples of the form `{:call, {module, function,
  arity}}`. Order in the trace mirrors the order messages arrived but is
  scheduler-dependent; do not rely on it. The deduplicated set of MFAs is
  deterministic given the same `fun` and the same `:forbidden_modules`.

  ## Why OTP 27+

  `:trace.session_create/3` and the surrounding session-scoped tracing API
  arrived in the new `:trace` module in OTP 27. Pre-27 trace patterns are
  VM-global and corrupt each other under parallel ExUnit; the session API
  is the reason the concurrency-stress test is achievable.
  `Crank.Application` enforces this baseline at boot via
  `CRANK_SETUP_002`.
  """

  alias Crank.PurityTrace.Session

  @typedoc "A trace target: a whole module, or an MFA (arity may be `:_`)."
  @type forbidden_target :: module() | {module(), atom(), arity_or_wildcard()}

  @typedoc "An arity, or `:_` to match any arity."
  @type arity_or_wildcard :: arity() | :_

  @typedoc "Normalised trace event collected from the worker."
  @type trace_event :: {:call, {module(), atom(), arity()}}

  @typedoc "Layer-C suppression entry; `:reason` is required and non-empty."
  @type allow_entry ::
          {module() | :_, atom() | :_, arity_or_wildcard(), [reason: String.t()]}

  @typedoc "What `trace_pure/2` returns."
  @type result ::
          {:ok, term(), [trace_event()]}
          | {:impurity, [Crank.Errors.Violation.t()], [trace_event()]}
          | {:resource_exhausted, :heap | :timeout | :trace_sync_timeout, [trace_event()]}

  @doc """
  Runs `fun` under an isolated trace session and returns a structured verdict.

  See the moduledoc for the option list and the synchronisation protocol.
  """
  @spec trace_pure((-> term()), keyword()) :: result()
  def trace_pure(fun, opts \\ []) when is_function(fun, 0) do
    Session.trace_one(fun, opts)
  end

  # ── Default forbidden list (runtime tracing scope) ─────────────────────────

  @doc """
  Returns the default list of trace targets used when `:forbidden_modules`
  is not provided.

  The runtime list intentionally omits `:erlang.send/2`, `:erlang.spawn/_`,
  and similar BIFs that the runtime layer cannot distinguish from the
  worker's own lifecycle traffic. Those are caught by the static checks
  (`CRANK_PURITY_005`) at compile time.

  Application-named infrastructure modules (Repo, Ecto, HTTPoison, Tesla,
  Finch, Req, Swoosh, Bamboo, Mailer, Oban, etc.) are derived from
  `Crank.Check.Blacklist.runtime_module_targets/0` and merged into the
  default list, so the static and runtime layers agree on canonical
  infra names. Prefix matchers (e.g. `{:prefix, "Ecto"}` in the static
  blacklist) are expanded by walking `:code.all_loaded/0` at call time,
  so submodules like `Ecto.Query`, `Ecto.Multi`, `Swoosh.Mailer.*` are
  covered without manual opt-in (Codex review #28 fix).

  User-aliased names (`MyApp.Repo`) are NOT covered by default — pass
  them via `:forbidden_modules` from the test that knows the
  application's surface, or rely on Boundary's topology check for
  that case.
  """
  @spec default_forbidden_targets() :: [forbidden_target()]
  def default_forbidden_targets do
    Session.static_targets() ++ Session.prefix_targets()
  end
end
