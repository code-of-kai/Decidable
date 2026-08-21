defmodule Crank.Server do
  @moduledoc """
  Runs a Crank module inside `:gen_statem`. Same callbacks as pure mode;
  the Server is the one place where declared wants become real side effects.

  `turn/2` replies with `c:Crank.reading/2` after the transition. `reading/1`
  queries without advancing. `cast/2` is async fire-and-forget. `resume/2`
  starts from a snapshot without calling `c:Crank.start/1`.

  ## Inbound messages

  Raw messages delivered via `send/2` arrive as `:info` events and are routed
  straight to `c:Crank.turn/3`. Monitor references (`:DOWN`), exit signals
  (`:EXIT`, when the machine traps exits), and stray sends from unrelated
  processes all reach `turn/3`. If your machine establishes monitors or traps
  exits, add explicit `turn/3` clauses for those message shapes, or a
  catch-all `def turn(_msg, state, memory), do: :stay` to tolerate unknown
  inputs. Without a clause, unhandled messages raise `FunctionClauseError`
  and terminate the process; the supervisor restarts from `c:Crank.start/1`.

  ## Telemetry

  - `[:crank, :start]` — on `start_link/3` boot; `%{module, state, memory}`.
  - `[:crank, :resume]` — on `resume/2`; `%{module, state, memory}`.
  - `[:crank, :transition]` — on every state change; `%{module, from, to,
    old_state, new_state, event, memory, visit_seq}`. `from`/`to` are the
    historical keys; `old_state`/`new_state` are the same values. Pure-mode
    `Crank.turn/2` emits nothing: this channel is the adapter's observation
    of edges, not part of the machine's semantics.
  - `[:crank, :exception]` — when `c:Crank.turn/3` raises, throws, or exits;
    `%{module, state, event, memory, kind, reason, stacktrace}`. Emitted before
    the exception is re-raised and the process terminates.

  ## Journal, delivery, and `resume/2`

  Without a journal, `resume/2` still re-arms timers from snapshot `pending`
  deadlines (`max(deadline - now, 0)`), including timers current wants
  re-declare. Sends in the resumed state's `c:Crank.wants/2` still
  re-deliver. Recipients of those sends must be idempotent, or the effect
  belongs in a saga with durable delivery state.

  Pass `journal:` (a `Crank.Journal` impl, typically `Crank.Journal.ETS`) and
  a stable `id:` so the server consults the journal before interpreting each
  want and records after firing. Replayed visits are suppressed; a later
  genuine re-entry of the same state is a new `visit_seq` and fires again.

  `:delivery` chooses record-then-fire (`:at_most_once`) versus
  fire-then-record (`:at_least_once`, the default). Silent loss is worse than
  a detectable duplicate, which is why at-least-once is the default.

  Timeouts are converted to unix-ms deadlines at first interpretation and
  persisted on the journal. On resume the server re-arms
  `max(deadline - now, 0)`; an already-expired deadline delivers immediately.
  The duration is measured from first arrival in the state (the visit), not
  from process start. Pass `clock:` to inject a `Crank.Clock` for tests.

  ## Naming

  Pass `:name` in `opts` and it is forwarded to `:gen_statem.start_link/4`
  untouched: atoms become `{:local, name}`; `{:via, Registry, {reg, id}}`,
  `{:global, term}`, and `{:local, atom}` are used as-is.
  """

  @typedoc "A pid, registered name, or `{name, node}` tuple."
  @type server :: GenServer.server()

  @typedoc "Return value of `start_link/3` and `resume/2`."
  @type on_start :: {:ok, pid()} | :ignore | {:error, term()}

  @doc """
  Starts a supervised `Crank` process linked to the caller.

  Pass `:name` in `opts` to register the process. All other options are
  forwarded to `:gen_statem.start_link/3` (`:debug`, `:spawn_opt`, etc.).
  """
  @typedoc """
  Optional resource limits applied to the running machine. See
  `Crank.Server` module docs for the Mode A / Mode B distinction.

    * `:max_heap_size` — process heap cap **in bytes**. Converted to BEAM
      words via `:erlang.system_info(:wordsize)` before being passed to
      `Process.flag(:max_heap_size, _)`. In Mode A (no `:turn_timeout`) the
      cap applies to the gen_statem process itself. In Mode B the cap
      applies to the worker task that runs `turn/3`.
    * `:turn_timeout` — milliseconds; if set, every `turn/3` call runs in a
      `Task.Supervisor.async_nolink/3` worker that is killed on timeout.
      Without this, no worker is spawned and behaviour is unchanged from
      pre-resource-limits Crank.Server (Mode A).
  """
  @type resource_limits :: [
          max_heap_size: pos_integer(),
          turn_timeout: pos_integer()
        ]

  @spec start_link(module(), term(), keyword()) :: on_start()
  def start_link(module, args \\ [], opts \\ []) do
    {name, extras, gen_opts} = split_opts(opts, module)
    do_start({:start, module, args, extras}, name, gen_opts)
  end

  @doc """
  Supervisor child spec. The machine module is domain data; this adapter
  is the process.

      children = [
        {Crank.Server, MyApp.VendingMachine},
        {Crank.Server, {MyApp.VendingMachine, [price: 75]}},
        {Crank.Server, {MyApp.VendingMachine, [], [name: :vm, restart: :transient]}}
      ]

  `:restart` and `:shutdown` are spec fields and are not forwarded to
  `start_link/3`. Child id is the machine module.
  """
  @spec child_spec(module() | {module(), term()} | {module(), term(), keyword()}) ::
          Supervisor.child_spec()
  def child_spec(module) when is_atom(module) do
    child_spec({module, [], []})
  end

  def child_spec({module, args}) when is_atom(module) do
    child_spec({module, args, []})
  end

  def child_spec({module, args, opts}) when is_atom(module) and is_list(opts) do
    {restart, opts} = Keyword.pop(opts, :restart, :permanent)
    {shutdown, opts} = Keyword.pop(opts, :shutdown, 5_000)

    %{
      id: module,
      start: {__MODULE__, :start_link, [module, args, opts]},
      restart: restart,
      shutdown: shutdown
    }
  end

  @doc """
  Starts a supervised process from a snapshot. Skips `c:Crank.start/1`,
  re-arms the resumed state's wants (consulting the journal when one is
  given), emits `[:crank, :resume]` telemetry.
  """
  @spec resume(Crank.snapshot(), keyword()) :: on_start()
  def resume(%{module: module, state: _, memory: _} = snapshot, opts \\ []) do
    {name, extras, gen_opts} = split_opts(opts, module)
    do_start({:resume, snapshot, extras}, name, gen_opts)
  end

  @doc """
  Returns the running machine as a snapshot map: module, state, memory,
  visit_seq, engine, and `pending`. Does not call `c:Crank.turn/3`. A live
  server is `:running`.

  `pending` is shell timer state (effect id, event, kind, unix-ms deadline).
  Named timeouts that outlive the arming state's `wants/2` live here.
  `Crank.snapshot/1` stays domain-only and omits `pending`.
  """
  @spec snapshot(server(), timeout()) :: map()
  def snapshot(server, timeout \\ 5_000) do
    :gen_statem.call(server, :"$crank_snapshot", timeout)
  end

  @doc """
  Delivers pending timeouts whose deadline is at or before the injected
  clock. Used with `Crank.Clock.Manual` so tests can advance time without
  sleeping. A no-op when nothing is expired.
  """
  @spec sync_clock(server(), timeout()) :: :ok
  def sync_clock(server, timeout \\ 5_000) do
    :gen_statem.call(server, :"$crank_sync_clock", timeout)
  end

  @doc """
  Advances the machine by one event. Synchronous. Returns the new reading.

  The reply is always `c:Crank.reading/2` applied to the state and memory
  after the transition. User code cannot declare replies — they are a
  property of arrival at the new state, not the edge that produced it.
  """
  @spec turn(server(), term(), timeout()) :: term()
  def turn(server, event, timeout \\ 5_000) do
    :gen_statem.call(server, {:"$crank_turn", event}, timeout)
  end

  @doc """
  Like `turn/3`, but the reply is `{reading, engine}`.

  `engine` is `:running` after `:next`/`:stay`, or `{:off, reason}` after
  `{:stop, reason, memory}`. `Crank.Server.Turns` uses this so halt-on-stop
  does not race a `:DOWN` receive.
  """
  @spec turn_with_engine(server(), term(), timeout()) ::
          {term(), :running | {:off, term()}}
  def turn_with_engine(server, event, timeout \\ 5_000) do
    :gen_statem.call(server, {:"$crank_turn_engine", event}, timeout)
  end

  @doc "Fire-and-forget variant. Returns `:ok` immediately. The caller never sees the reading."
  @spec cast(server(), term()) :: :ok
  def cast(server, event) do
    :gen_statem.cast(server, event)
  end

  @doc "Returns the current reading without advancing the machine. No `c:Crank.turn/3` call."
  @spec reading(server(), timeout()) :: term()
  def reading(server, timeout \\ 5_000) do
    :gen_statem.call(server, :"$crank_reading", timeout)
  end

  @doc "Stops the server. Reason defaults to `:normal`, timeout to `:infinity`."
  @spec stop(server(), term(), timeout()) :: :ok
  def stop(server, reason \\ :normal, timeout \\ :infinity) do
    :gen_statem.stop(server, reason, timeout)
  end

  defp split_opts(opts, default_id) do
    {name, opts} = Keyword.pop(opts, :name)
    {resource_limits, opts} = Keyword.pop(opts, :resource_limits, [])
    {journal, opts} = Keyword.pop(opts, :journal)
    {id, opts} = Keyword.pop(opts, :id, default_id)
    {delivery, opts} = Keyword.pop(opts, :delivery, :at_least_once)
    {clock, opts} = Keyword.pop(opts, :clock, {Crank.Clock.Native, nil})

    extras = %{
      resource_limits: resource_limits,
      journal: journal,
      id: id,
      delivery: delivery,
      clock: normalize_clock(clock)
    }

    {name, extras, opts}
  end

  defp normalize_clock({mod, state}) when is_atom(mod), do: {mod, state}
  defp normalize_clock(Crank.Clock.Native), do: {Crank.Clock.Native, nil}
  defp normalize_clock(pid) when is_pid(pid), do: {Crank.Clock.Manual, pid}

  defp do_start(init_arg, nil, gen_opts) do
    :gen_statem.start_link(Crank.Server.Adapter, init_arg, gen_opts)
  end

  defp do_start(init_arg, {:via, _, _} = name, gen_opts) do
    :gen_statem.start_link(name, Crank.Server.Adapter, init_arg, gen_opts)
  end

  defp do_start(init_arg, {:global, _} = name, gen_opts) do
    :gen_statem.start_link(name, Crank.Server.Adapter, init_arg, gen_opts)
  end

  defp do_start(init_arg, {:local, _} = name, gen_opts) do
    :gen_statem.start_link(name, Crank.Server.Adapter, init_arg, gen_opts)
  end

  defp do_start(init_arg, name, gen_opts) when is_atom(name) do
    :gen_statem.start_link({:local, name}, Crank.Server.Adapter, init_arg, gen_opts)
  end
end

defmodule Crank.Server.Adapter do
  @moduledoc false
  alias Crank.Server.Effects

  # The gen_statem implementation. Users interact via `Crank.Server`.
  #
  # callback_mode is plain :handle_event_function — not :state_enter. All
  # wants-derived actions (state timeouts, internal events, sends, telemetry)
  # fire from the transition return tuple. :state_enter is avoided because
  # it forbids :next_event actions, which {:next, event} wants need.
  #
  # Telemetry:
  #   [:crank, :start]      — emitted in init on fresh start
  #   [:crank, :resume]     — emitted in init on resume
  #   [:crank, :transition] — emitted from turn handlers on every state change

  @behaviour :gen_statem

  @type t :: %__MODULE__{
          module: module(),
          memory: term(),
          resource_limits: keyword(),
          visit_seq: non_neg_integer(),
          journal: Crank.Journal.t() | nil,
          id: term(),
          delivery: :at_least_once | :at_most_once,
          clock: Crank.Clock.t(),
          pending: map()
        }

  @enforce_keys [:module, :memory]
  defstruct [
    :module,
    :memory,
    resource_limits: [],
    visit_seq: 0,
    journal: nil,
    id: nil,
    delivery: :at_least_once,
    clock: {Crank.Clock.Native, nil},
    pending: %{}
  ]

  @impl :gen_statem
  def callback_mode, do: :handle_event_function

  # ──────────────────────────────────────────────────────────────────────────
  # Init — fire [:crank, :start] or [:crank, :resume], then arm initial wants
  # ──────────────────────────────────────────────────────────────────────────

  @impl :gen_statem
  def init({:start, module, args, extras}) do
    extras = normalize_extras(extras, module)
    apply_mode_a_heap_cap!(extras.resource_limits)
    Code.ensure_loaded(module)

    if function_exported?(module, :turn, 3) do
      case module.start(args) do
        {:ok, state, memory} ->
          emit(:start, %{module: module, state: state, memory: memory})

          data = %__MODULE__{
            module: module,
            memory: memory,
            resource_limits: extras.resource_limits,
            visit_seq: 0,
            journal: extras.journal,
            id: extras.id,
            delivery: extras.delivery,
            clock: extras.clock
          }

          {actions, data} = arm_wants(data, state)
          {:ok, state, data, actions}

        {:stop, reason} ->
          {:stop, reason}

        other ->
          {:stop, {:bad_start_result, other}}
      end
    else
      {:stop, {:bad_module, module}}
    end
  end

  # Backwards-compatible 3-element shape (no extras).
  def init({:start, module, args}), do: init({:start, module, args, %{}})

  def init({:resume, %{module: module, state: state, memory: memory} = snapshot, extras}) do
    extras = normalize_extras(extras, module)
    apply_mode_a_heap_cap!(extras.resource_limits)
    Code.ensure_loaded(module)

    if function_exported?(module, :turn, 3) do
      emit(:resume, %{module: module, state: state, memory: memory})

      pending = restore_pending(snapshot)

      data = %__MODULE__{
        module: module,
        memory: memory,
        resource_limits: extras.resource_limits,
        visit_seq: Map.get(snapshot, :visit_seq, 0),
        journal: extras.journal,
        id: extras.id,
        delivery: extras.delivery,
        clock: extras.clock,
        pending: pending
      }

      ctx = %{
        journal: data.journal,
        id: data.id,
        visit_seq: data.visit_seq,
        delivery: data.delivery,
        clock: data.clock
      }

      wants = module_wants(module, state, memory)
      {actions, pending} = Effects.plan_resume(pending, wants, ctx)
      {:ok, state, %{data | pending: pending}, actions}
    else
      {:stop, {:bad_module, module}}
    end
  end

  # Backwards-compatible 2-element shape (no extras).
  def init({:resume, snapshot}), do: init({:resume, snapshot, %{}})

  defp normalize_extras(resource_limits, default_id) when is_list(resource_limits) do
    normalize_extras(%{resource_limits: resource_limits}, default_id)
  end

  defp normalize_extras(extras, default_id) when is_map(extras) do
    %{
      resource_limits: Map.get(extras, :resource_limits, []),
      journal: Map.get(extras, :journal),
      id: Map.get(extras, :id, default_id),
      delivery: Map.get(extras, :delivery, :at_least_once),
      clock: Map.get(extras, :clock, {Crank.Clock.Native, nil})
    }
  end

  defp restore_pending(%{pending: pending}) when is_map(pending), do: pending
  defp restore_pending(_), do: %{}

  # Mode A only: heap cap applies to gen_statem itself when `turn_timeout`
  # is not set. In Mode B the cap is applied to the worker task at spawn
  # time; setting it on the gen_statem would enforce on the wrong process.
  # Translate a byte-denominated heap cap into BEAM words. The
  # `Process.flag(:max_heap_size, %{size: _})` API takes words, but our
  # public `:max_heap_size` option is documented in bytes (matching
  # `Crank.PurityTrace`). Doing the conversion in one place keeps the two
  # paths in sync — see the regression test in
  # `test/crank/server_resource_limits_test.exs`.
  defp heap_size_words(bytes) when is_integer(bytes) and bytes > 0 do
    div(bytes, :erlang.system_info(:wordsize))
  end

  defp apply_mode_a_heap_cap!(resource_limits) do
    cond do
      Keyword.has_key?(resource_limits, :turn_timeout) ->
        :ok

      heap = Keyword.get(resource_limits, :max_heap_size) ->
        Process.flag(:max_heap_size, %{
          size: heap_size_words(heap),
          kill: true,
          error_logger: false
        })

        :ok

      true ->
        :ok
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Synchronous turn — auto-reply with reading
  # ──────────────────────────────────────────────────────────────────────────

  @impl :gen_statem
  def handle_event({:call, from}, {:"$crank_turn", event}, state, data) do
    handle_turn_call(from, event, state, data, :reading_only)
  end

  def handle_event({:call, from}, {:"$crank_turn_engine", event}, state, data) do
    handle_turn_call(from, event, state, data, :with_engine)
  end

  # Read-only projection — no turn/3, no state change, no telemetry
  def handle_event({:call, from}, :"$crank_reading", state, data) do
    reply = reading_of(data.module, state, data.memory)
    {:keep_state_and_data, [{:reply, from, reply}]}
  end

  def handle_event({:call, from}, :"$crank_snapshot", state, data) do
    snap = %{
      module: data.module,
      state: state,
      memory: data.memory,
      visit_seq: data.visit_seq,
      engine: :running,
      pending: data.pending
    }

    {:keep_state_and_data, [{:reply, from, snap}]}
  end

  def handle_event({:call, from}, :"$crank_sync_clock", _state, data) do
    now = Crank.Clock.unix_ms(data.clock)

    {expired, kept} =
      Enum.split_with(data.pending, fn
        {_id, %{deadline: deadline}} -> deadline <= now
        _ -> false
      end)

    pending =
      Map.new(kept ++ Enum.map(expired, fn {id, entry} -> {id, %{entry | kind: :internal}} end))

    actions =
      [{:reply, from, :ok}] ++
        Enum.map(expired, fn {_id, entry} ->
          {:next_event, :internal, Effects.envelope(entry)}
        end)

    {:keep_state, %{data | pending: pending}, actions}
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Cast, info, timeout, internal — route to turn/3, arm wants on transition
  # ──────────────────────────────────────────────────────────────────────────

  def handle_event(:cast, event, state, data), do: route_turn(event, state, data)
  def handle_event(:info, msg, state, data), do: route_turn(msg, state, data)

  def handle_event(:state_timeout, {:crank_effect, id, event}, state, data) do
    data = %{data | pending: Effects.note_delivered(data.pending, id, data.journal)}
    route_turn(event, state, data)
  end

  def handle_event(:internal, {:crank_effect, id, event}, state, data) do
    data = %{data | pending: Effects.note_delivered(data.pending, id, data.journal)}
    route_turn(event, state, data)
  end

  # Named generic timeout fired by `{:after, name, ms, event}` want.
  def handle_event({:timeout, _name}, {:crank_effect, id, event}, state, data) do
    data = %{data | pending: Effects.note_delivered(data.pending, id, data.journal)}
    route_turn(event, state, data)
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Helpers
  # ──────────────────────────────────────────────────────────────────────────

  defp handle_turn_call(from, event, state, data, reply_mode) do
    case call_turn_with_limits(data, event, state) do
      {:next, new_state, new_memory} ->
        data = advance_visit(data, new_memory)
        emit_transition(data, state, new_state, event)

        reply =
          wrap_turn_reply(reply_mode, reading_of(data.module, new_state, new_memory), :running)

        {want_actions, data} = arm_wants(data, new_state)

        actions =
          [{:reply, from, reply}] ++
            cancel_stale_timeout(state, new_state) ++
            want_actions

        {:next_state, new_state, data, actions}

      {:stay, new_memory} ->
        reply = wrap_turn_reply(reply_mode, reading_of(data.module, state, new_memory), :running)
        {:keep_state, %{data | memory: new_memory}, [{:reply, from, reply}]}

      :stay ->
        reply = wrap_turn_reply(reply_mode, reading_of(data.module, state, data.memory), :running)
        {:keep_state_and_data, [{:reply, from, reply}]}

      {:stop, reason, new_memory} ->
        reply =
          wrap_turn_reply(
            reply_mode,
            reading_of(data.module, state, new_memory),
            {:off, reason}
          )

        {:stop_and_reply, reason, [{:reply, from, reply}], %{data | memory: new_memory}}

      other ->
        raise_bad_turn(data.module, state, other)
    end
  end

  defp wrap_turn_reply(:reading_only, reading, _engine), do: reading
  defp wrap_turn_reply(:with_engine, reading, engine), do: {reading, engine}

  defp route_turn(event, state, data) do
    case call_turn_with_limits(data, event, state) do
      {:next, new_state, new_memory} ->
        data = advance_visit(data, new_memory)
        emit_transition(data, state, new_state, event)
        {want_actions, data} = arm_wants(data, new_state)

        actions = cancel_stale_timeout(state, new_state) ++ want_actions
        {:next_state, new_state, data, actions}

      {:stay, new_memory} ->
        {:keep_state, %{data | memory: new_memory}}

      :stay ->
        :keep_state_and_data

      {:stop, reason, new_memory} ->
        {:stop, reason, %{data | memory: new_memory}}

      other ->
        raise_bad_turn(data.module, state, other)
    end
  end

  # Dispatches to Mode A (in-process) or Mode B (worker-task with timeout)
  # based on resource_limits. Mode A is the default behaviour preserved
  # for backwards compatibility; Mode B engages only when `turn_timeout`
  # is explicitly configured on `start_link`.
  defp call_turn_with_limits(data, event, state) do
    case Keyword.get(data.resource_limits, :turn_timeout) do
      nil ->
        # Mode A: direct in-process call. Heap cap (if any) was applied
        # in init/1 and is enforced by the BEAM on the gen_statem itself.
        call_turn(data.module, event, state, data.memory)

      timeout when is_integer(timeout) and timeout > 0 ->
        # Mode B: spawn a worker under Crank.TaskSupervisor that runs
        # turn/3, set the worker's heap cap before invoking, then await
        # with Task.yield/2 + Task.shutdown(:brutal_kill) on timeout.
        call_turn_in_worker(data, event, state, timeout)
    end
  end

  defp call_turn_in_worker(data, event, state, timeout) do
    fun = build_worker_fun(data, event, state)

    case start_worker_task(fun) do
      {:ok, task} ->
        # Codex review #27 (2026-05-08): preserve timeout provenance
        # explicitly. The previous `Task.yield(...) || Task.shutdown(...)`
        # idiom collapsed two distinct outcomes into one value: a
        # `{:exit, :killed}` returned by `Task.shutdown/2` after a
        # yield-timeout was indistinguishable from a heap-cap kill
        # observed by `Task.yield/2`, and got misclassified as
        # `CRANK_RUNTIME_001` (heap) instead of `CRANK_RUNTIME_002`
        # (timeout). Branch on yield result first: if yield returned
        # nil, the user's turn did not finish in time — that is a
        # timeout regardless of what shutdown subsequently observed.
        case Task.yield(task, timeout) do
          nil ->
            _ = Task.shutdown(task, :brutal_kill)
            handle_worker_timeout(data, event, state, timeout)

          yield_result ->
            handle_worker_outcome(yield_result, data, event, state, timeout)
        end

      :saturated ->
        # Crank.TaskSupervisor has reached max_children. This is a
        # system-health failure, not a purity violation. Stop the
        # gen_statem with a distinct reason so supervision restarts it.
        exit({:crank_supervisor_saturated, data.module})

      :supervisor_down ->
        exit({:crank_supervisor_unavailable, data.module})
    end
  end

  defp build_worker_fun(%{module: module, memory: memory, resource_limits: limits}, event, state) do
    fn ->
      apply_worker_heap_cap(limits)

      # We catch and forward exceptions so the gen_statem can re-raise
      # them with the correct context, instead of seeing them as `:exit`.
      try do
        {:ok, module.turn(event, state, memory)}
      rescue
        e -> {:raised, :error, e, __STACKTRACE__}
      catch
        kind, reason when kind in [:exit, :throw] ->
          {:raised, kind, reason, __STACKTRACE__}
      end
    end
  end

  defp apply_worker_heap_cap(limits) do
    case Keyword.get(limits, :max_heap_size) do
      nil ->
        :ok

      bytes when is_integer(bytes) ->
        Process.flag(:max_heap_size, %{
          size: heap_size_words(bytes),
          kill: true,
          error_logger: false
        })
    end
  end

  defp handle_worker_outcome({:ok, {:ok, result}}, _data, _event, _state, _timeout), do: result

  defp handle_worker_outcome(
         {:ok, {:raised, :error, exception, stacktrace}},
         data,
         event,
         state,
         _timeout
       ) do
    emit_worker_exception(data, event, state, :error, exception, stacktrace)
    reraise exception, stacktrace
  end

  defp handle_worker_outcome(
         {:ok, {:raised, kind, reason, stacktrace}},
         data,
         event,
         state,
         _timeout
       )
       when kind in [:exit, :throw] do
    emit_worker_exception(data, event, state, kind, reason, stacktrace)
    :erlang.raise(kind, reason, stacktrace)
  end

  defp handle_worker_outcome({:exit, {:killed, _stack}}, data, event, state, _timeout) do
    # Worker was killed by Process.flag(:max_heap_size, kill: true).
    handle_resource_violation(self(), data, event, state, "CRANK_RUNTIME_001", :max_heap_exceeded)
  end

  defp handle_worker_outcome({:exit, :killed}, data, event, state, _timeout) do
    handle_resource_violation(self(), data, event, state, "CRANK_RUNTIME_001", :max_heap_exceeded)
  end

  defp handle_worker_outcome({:exit, reason}, data, event, state, _timeout) do
    # Other exit (e.g., supervisor ancestor died). Surface as exception
    # telemetry and propagate.
    emit_worker_exception(data, event, state, :exit, reason, [])
    exit(reason)
  end

  # Dedicated timeout path. Reached only when `Task.yield/2` returned
  # nil, i.e. the worker did not produce a result inside the deadline.
  # Whatever `Task.shutdown/2` returns afterwards (`nil`,
  # `{:exit, :killed}`, `{:exit, other}`) does not change the verdict:
  # the user's turn missed its deadline.
  defp handle_worker_timeout(data, event, state, timeout) do
    handle_resource_violation(
      self(),
      data,
      event,
      state,
      "CRANK_RUNTIME_002",
      {:turn_timeout, timeout}
    )
  end

  defp emit_worker_exception(
         %{module: module, memory: memory},
         event,
         state,
         kind,
         reason,
         stacktrace
       ) do
    emit(:exception, %{
      module: module,
      state: state,
      event: event,
      memory: memory,
      kind: kind,
      reason: reason,
      stacktrace: stacktrace
    })
  end

  # Wrapper around Task.Supervisor.async_nolink. On OTP 27+ the success
  # path always returns `%Task{}`; saturation surfaces as a `:noproc` /
  # `{:max_children, _}` exit signal, which we trap here. The
  # tagged-tuple return shape was a historical OTP contract that no
  # longer fires on supported releases.
  defp start_worker_task(fun) do
    %Task{} = task = Task.Supervisor.async_nolink(Crank.TaskSupervisor, fun)
    {:ok, task}
  catch
    :exit, {:noproc, _} ->
      :supervisor_down

    :exit, reason ->
      if saturation_exit?(reason),
        do: :saturated,
        else: :erlang.raise(:exit, reason, __STACKTRACE__)
  end

  defp saturation_exit?(reason) do
    case reason do
      {:max_children, _} -> true
      :max_children -> true
      _ -> false
    end
  end

  @spec handle_resource_violation(pid(), term(), term(), term(), binary(), term()) :: no_return()
  defp handle_resource_violation(_parent, data, event, state, code, reason) do
    emit(:exception, %{
      module: data.module,
      state: state,
      event: event,
      memory: data.memory,
      kind: :error,
      reason: {code, reason},
      stacktrace: []
    })

    # Re-raise so the gen_statem callback path observes the failure and
    # the supervisor restarts. `code` is the catalog code; the message
    # is human-readable for debug logs.
    raise RuntimeError, "[#{code}] Crank turn resource limit exceeded: #{inspect(reason)}"
  end

  # Wraps `module.turn/3` with exception telemetry. A raised exception becomes a
  # `[:crank, :exception]` event and is then re-raised so gen_statem terminates
  # cleanly and the supervisor restarts. Matches Ecto/Phoenix observability idiom.
  defp call_turn(module, event, state, memory) do
    module.turn(event, state, memory)
  rescue
    e ->
      stacktrace = __STACKTRACE__

      emit(:exception, %{
        module: module,
        state: state,
        event: event,
        memory: memory,
        kind: :error,
        reason: e,
        stacktrace: stacktrace
      })

      reraise e, stacktrace
  catch
    kind, reason when kind in [:exit, :throw] ->
      stacktrace = __STACKTRACE__

      emit(:exception, %{
        module: module,
        state: state,
        event: event,
        memory: memory,
        kind: kind,
        reason: reason,
        stacktrace: stacktrace
      })

      :erlang.raise(kind, reason, stacktrace)
  end

  # On same-state `{:next, ...}` re-entry, gen_statem does NOT auto-cancel the
  # pending state timeout (auto-cancel only fires on state-value changes). We
  # inject an explicit cancel so old timers don't survive into a state whose
  # wants no longer declares them. The subsequent wants_actions entries may
  # re-arm with a new timeout, which replaces the cancel.
  defp cancel_stale_timeout(old_state, new_state) do
    if old_state == new_state do
      [{:state_timeout, :cancel}]
    else
      []
    end
  end

  defp advance_visit(data, new_memory) do
    pending =
      data.pending
      |> Enum.reject(fn
        {_id, %{kind: :state}} -> true
        _ -> false
      end)
      |> Map.new()

    %{data | memory: new_memory, visit_seq: data.visit_seq + 1, pending: pending}
  end

  defp module_wants(module, state, memory) do
    if function_exported?(module, :wants, 2) do
      module.wants(state, memory)
    else
      []
    end
  end

  defp arm_wants(data, state) do
    wants = module_wants(data.module, state, data.memory)

    ctx = %{
      journal: data.journal,
      id: data.id,
      visit_seq: data.visit_seq,
      delivery: data.delivery,
      clock: data.clock
    }

    {actions, pending} = Effects.interpret(wants, ctx)

    {actions,
     %{data | pending: Effects.apply_pending(data.pending, actions, pending, data.journal)}}
  end

  defp reading_of(module, state, memory) do
    if function_exported?(module, :reading, 2) do
      module.reading(state, memory)
    else
      state
    end
  end

  defp emit_transition(data, from, to, event) do
    emit(:transition, %{
      module: data.module,
      from: from,
      to: to,
      old_state: from,
      new_state: to,
      event: event,
      memory: data.memory,
      visit_seq: data.visit_seq
    })
  end

  defp emit(name, metadata) do
    :telemetry.execute(
      [:crank, name],
      %{system_time: System.system_time()},
      metadata
    )
  end

  @spec raise_bad_turn(module(), term(), term()) :: no_return()
  defp raise_bad_turn(module, state, result) do
    raise ArgumentError,
          "#{inspect(module)}.turn/3 in state #{inspect(state)} " <>
            "returned invalid result: #{inspect(result)}"
  end
end
