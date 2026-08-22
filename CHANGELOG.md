# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- **Forged `%Crank{}` structs no longer dump or wrap_load.** The facade validates the exact six Crank keys and basic fields before `impl.dump/1`, so a tagged custom codec cannot accept a forged machine. `Plain.dump/1` is independently safe. Facade `load/2` requires a positive-version `{version, term}` envelope before delegation, then the same `Crank.t` gate before `{:ok, machine}`.
- **`mix tidewave` fail-fast on bind.** `TIDEWAVE_PORT` must be an integer `1..65535` (default 4001). `{:ok, pid} = Bandit.start_link(...)` on `{127, 0, 0, 1}`, then Mix monitors that pid until `:DOWN` and exits with the reason. There is no `--no-halt` and no `Agent.start`. Occupied, `0`, `65536`, and non-integer ports exit nonzero.
- **Resume emits one timer action per effect id.** `Effects.plan_resume/3` merges restored pending with current wants, keeps the restored deadline on the same id (anonymous and named), re-arms undeclared restored timers, and does not concatenate a fresh full-duration `arm_wants` action. Same name with a new id still replaces. No journal still uses the snapshot deadline.
- **`Crank.Server.snapshot/1` includes `pending`.** Named timeouts that outlive the arming state's `wants/2` re-arm on `resume/2` from that map. `Crank.snapshot/1` stays domain-only.
- **`Clock.unix_ms/1` loads the impl before `function_exported?/3`.** Without that, an unloaded `Clock.Native` looks like a monotonic-only clock and the first persisted deadline is monotonic milliseconds (on this VM, `abs(unix-now)` was `2363786538243`). Journal optional deadline callbacks use the same load-then-export check.

### Changed

- **Server callback `state` is a mirror of `data.machine.state`.** Timer cancel uses the aggregate's previous state, not a separate callback copy. Transition order is `Crank.turn/2` (including `wants/2`) then `reading/2` then `[:crank, :transition]` then dispatch; a `wants/2` or `reading/2` raise emits no transition telemetry. `[:crank, :exception]` is a `Crank.turn/2` aggregate failure (user `turn/3` or `wants/2`); metadata `state`/`memory` are the source machine; a `reading/2` raise is outside that event. A wants failure after `:stay` or `:stop` supersedes the stay/stop outcome.
- **`Crank.instantiate/2` is the typed start boundary.** `{:ok, machine}`, `{:stop, reason}`, `{:error, {:module_unavailable, module, reason}}`, `{:error, {:missing_callback, module, function, arity}}`, `{:error, {:invalid_start_result, value}}`. Callback raise, throw, and exit from `start/1` or initial `wants/2` propagate verbatim. `new/2` and Server share `instantiate/2`; `new/2` still raises. Resume of `engine: {:off, reason}` is `{:error, {:already_off, reason}}` before telemetry or arming. Mode B timeout covers the whole `Crank.turn/2` aggregate, including `wants/2`.
- **`Crank.Server.Adapter` drives `Crank.instantiate/2`, `Crank.resume/1`, and `Crank.turn/2`.** The shell does not call the user module's `turn/3`. Snapshot is `Crank.snapshot/1` plus shell `pending`. Mode B runs `Crank.turn/2` on a `%Crank{}`.
- **`Crank.Recovery.Snapshot.ETS`** is the in-memory bag of dumped snapshot terms. It left the codec namespace (`Crank.Snapshot.ETS`); `Snapshot.Plain` remains the dump/load format. No compatibility alias.
- **Persisted deadlines are unix milliseconds**, not monotonic time. `Clock.unix_ms/1` is `System.system_time/1` on Native and the test counter on Manual.
- **`{:cancel, name}` tombstones the named pending row** (journal `record_fired` + `delete_deadline`) so a manual `sync_clock` cannot deliver it. `Crank.Server.Turns` no longer waits 25ms per live step for `:DOWN`; domain stop is in the `turn_with_engine/3` reply.
- **`Crank.Server.turn_with_engine/3`** replies `{reading, engine}` so `Crank.Server.Turns` halt-on-stop does not race a `:DOWN` window. `turn/3` is unchanged.
- **`child_spec/1` lives on `Crank.Server`**, not on `use Crank`. Supervisor children are `{Crank.Server, Mod}`, `{Crank.Server, {Mod, args}}`, or `{Crank.Server, {Mod, args, opts}}`.
- **Pending effects are keyed by effect id**, not gen_statem event shape. Distinct wants that share a payload no longer `Map.merge` into one row. Timeout and internal payloads wrap `{:crank_effect, id, event}` in the adapter and unwrap before `turn/3`.
- **`Crank.Journal` is a process-local fired-marker**, not an outbox. `prune_through/3` keeps the current visit (`seq < v`).
- **`Crank.resume/1` is hydration only.** It no longer reads the clock or emits `[:crank, :resume]`. Process-shell resume telemetry stays on `Crank.Server.resume/2`.
- **Telemetry is observation, not a persistence port.** `guides/hexagonal-architecture.md` no longer claims a raised `Repo.insert!` handler aborts the transition. Installed `:telemetry` catches handler failures, detaches the handler, and continues. Transition telemetry runs after `Crank.turn/2` (including `wants/2`) and `reading/2`, and before dispatch and `{:next_state, ...}`. Restorable snapshot examples require `visit_seq`; they do not default it to `0`.
- **Property suite is opt-in.** `mix test` excludes `:property`. `mix test.prop` (alias for `mix test --include property`, `MIX_ENV=test` via `cli/0`) runs it. Iteration count is `CRANK_PROP_RUNS` (default `100`), compiled into `@runs` in the property modules. `Crank.MachineInvariantsTest` and `Crank.Property.ExamplesPurityTest` use `timeout: :infinity`. The purity module is `async: false` so cases do not queue on `Crank.PurityTrace.Coordinator`.

### Added

- **`Crank.Server.Durable.start_link/5` and `child_spec/1`.** Required `:name` is acquired by `:gen_statem.start_link/4` before `Store.load/2`. Child id is `{Crank.Server.Durable, machine_id}`; restart is always `:transient`. The public module exports only those two functions. `Crank.Server.Durable.Child.start_link/5` maps only exact initial `{:shutdown, {:crank_store_conflict, id, expected}}` to `:ignore`; direct `start_link/5` keeps that error. `start_link/5` rejects `:restart` and `:shutdown`; `child_spec/1` consumes them. Loaded `engine: {:off, _}` recovery returns `:ignore` after draining residual immediates, with no machine or Clock callbacks. Users reuse `Crank.Server.turn/3`, `turn_with_engine/3`, `cast/2`, `reading/2`, `sync_clock/2`, and `stop/3`. No Durable snapshot/resume. `:journal`, `:id`, and `:resource_limits` are rejected. ALO and AMO create-send both end at store version 2.
- **Library Boundary contract is five top-level roots.** Relaxed `Crank` owns Persistence, Snapshot, and Turns and exports the documented core surface (`{Check, []}` mass-export, Term, Snapshot/Payload/Plain, Turns). Strict siblings: `Recovery` (`deps: [Crank]`), `Server` (`deps: [Crank, Recovery]`), `Server.Durable` (facade), `Mix` (`deps: [Crank, Mix]`, three Mix tasks classified here). Self-host compiler is `:boundary` in `:dev`/`:test` only, `runtime: false`. Exports are root-relative. Boundary is topology, not purity or security.
- **`Crank.Recovery.Store` is an opaque CAS.** `validate(machine_id, snapshot, pending)` is the gate for `commit/5` and `load/2`. `commit(store, id, expected, snapshot, next_pending)` replaces the snapshot and the full ordered live pending list. Extra snapshot keys are rejected (`%Crank{}` is extra). Snapshot `module` is an atom. `expected_version` is an integer `>= 0`; a loaded version must be `> 0`. Invalid rows return tagged `{:invalid_pending, _}` / `{:invalid_snapshot, _}` / `{:invalid_id, _}` / `{:invalid_version, _}` and do not write. There is no public `apply_delta/2` and no delta algebra. A `nil` store is `{:error, :no_store}`. Live `turn/2` does not go through the store. `Crank.Server.Durable` is the durable process shell.
- **Store pending is an ordered live list of four-key intents.** Exact keys: `id`, `want`, `due_at`, `delivery`. Canonical `id` is `{machine_id, visit, Journal.digest(want)}`. Timer targets are unique by `===`. Off (`engine: {:off, _}`) pending is immediate-only. Durable send dests are registered names (`atom` or `{atom, node}`), never a raw pid. Telemetry names are nonempty proper lists of atoms (`[]` is malformed; `:telemetry.execute/3` rejects it). Extra keys (including `status`) are malformed. Invalid pending is `{:error, {:invalid_pending, reason}}` and does not write.
- **`Store.ETS` CAS is a whole-row replace.** The match binds `:"$1"` and guards `=:=` against `{const, id}`. The replacement body reuses `:"$1"` as the key. `next` is an integer literal. `{const, whole_row}` is not a valid `select_replace` body, so ids `:_` and `:"$1"` compare as data. Creation is `:ets.insert_new/2`. `load/2` returns `{:error, {:invalid_row, row}}` when lookup is a single object that is not `{id, version, snapshot, pending}`; a too-short or too-long planted tuple does not raise.
- **Resume keeps a restored deadline** when current `wants/2` re-declares the same effect id, so remaining time is not reset.
- **`EffectPlan` is `plan_create/4` and `plan_turn/4`.** Machines are `%Crank{}`; the snapshot is `Crank.snapshot/1` then `Store.snapshot!/1`. Cause is `:none | {:delivered, id, event}`. The plan is the CAS proposal `%{machine_id, expected_version, snapshot, next_pending}`. `ctx.now_ms` is the clock; there is no Clock call. Same/off never read wants. `Store.validate/3` is the row gate. `fold_wants/1` is private. There is no `plan/2`, `drain` key, or `after_commit`.
- **`Crank.Server.Durable.Transaction` commits locally and drains immediates only.** `commit_entry/2` never reloads. Success is only `version === expected + 1`. The only shutdown class is an explicit returned CAS conflict (`{:shutdown, {:crank_store_conflict, id, expected}}`). Bogus success, generic `{:error, reason}`, and malformed results are `{:error, {:crank_store_error, id, reason}}`, including `load_entry/2` (`:shutdown`, `{:shutdown, _}`, `:bogus`). Raise/throw/exit from Store load or commit is `{:error, {:crank_store_callback_failure, op, id, kind, reason}}`. `drain_immediate/3` returns the newest base and does not freeze deferred timer actions at a pre-dispatch timestamp. AMO is claim CAS then dispatch. ALO computes `plan_complete_alo` before dispatch, then dispatch then complete CAS.
- **`Crank.Server.Durable.Runtime` is the provenance resolver and timer compiler.** Call/cast/info wrappers are `:domain`. Actual `:state_timeout`, `{:timeout, name}`, and `:internal` envelopes resolve live pending with `===`: missing id is `:stale`, a match is `{:delivered, id, event}`, a present mismatch fails, a malformed actual wrapper raises, and any other event type fails closed. Internal envelopes are tagged `:next` or `:expired` and must match the stored want; send and telemetry never resolve as delivered. `compile_arms/4` diffs authoritative pending: the due slot is excluded, carried future ids retain when Protocol omits their arms, removed or replaced slots cancel, new OTP arms come only from explicit `{:arm_timer, _, remaining}`, and `deliver_expired`/`queue_next` compile to tagged `{:next_event, :internal, {:crank_effect, kind, id, event}}`. A Manual clock cancels and clears every armed slot and suppresses OTP arms.
- **`EffectProtocol` is claim/complete/one-step recovery over a Store row.** Positive bases are `Store.commit/5` then `Store.load/2`. AMO recovery is `{:claim_amo, id}` only; `plan_claim_amo/2` returns `execute` after the caller commits that proposal. ALO recovery is `{:dispatch_alo, intent}` because it executes before completion CAS. With no immediate left, recovery takes one earliest due trigger from that pre-turn pending (`{:deliver_expired, intent}` when `due_at <= now_ms`, or `{:queue_next, intent}`; `:next` is always due) and does not arm or queue the rest. Future timers batch as `{:arm_timer, intent, remaining}` with `remaining > 0` only when no due trigger remains. After a successful CAS the trusted base advances locally from `{returned_version, proposal.snapshot, proposal.next_pending}`; a post-success reload is not the next base. The module does not dispatch. Identities compare with `===`.
- **Effect journal.** `Crank.Journal` is the process-local fired-marker (`record_fired/2`, `fired?/2`, deadline persist, prune). `Crank.Journal.ETS` is the in-memory reference implementation. `Crank.Server` accepts `journal:`, `id:`, and `delivery:` (`:at_least_once` default, fire-then-record; `:at_most_once` is record-then-fire). Effect identity is `{machine_id, visit_seq, digest(want)}`. Duplicate wants in one visit raise.
- **`visit_seq` and `engine` on the portable snapshot.** `visit_seq` increments in the pure core on every `:next`. `Crank.snapshot/1` includes both; `resume/1` of a pre-visit-seq map loads at `0`, of a pre-engine map at `:running`. `Crank.Snapshot.Plain` dump is version 3.
- **`Crank.replay/3`.** Blessed event-sourcing fold. Pure, fires nothing, visit sequence identical across replays. `:from` hydrates a snapshot and replays the event tail.
- **`Crank.Snapshot`.** Versioned `dump` / `load` / `migrate` (the `code_change` / Ecto-migration analogue). `dump` and `load` are tagged; `migrate/2` is `{:ok, term} | {:error, term}` only. The facade rejects a raw dump or a non-`%Crank{}` load. `Crank.Snapshot.Plain` is the default format; `Crank.Recovery.Snapshot.ETS` stores dumped terms (Recovery, not codec). `ETS.put/3` tags invalid dumped terms.
- **`Crank.Persistence.Term` is the recursive portability walker.** Pid, port, ref, fun, and improper lists are tagged with a path. `portable/2` takes the prefix in reported order. `Crank.Snapshot.Payload` is the five-key snapshot gate and calls Term. Store order is portable id, snapshot envelope, total pending schema (explicit improper-tail clause), then Term on the normalized pending list. Shape/module/visit/engine stay `{:invalid_snapshot, snapshot}`. Load rejects a nonportable id before `mod.load/2`. `Store.row_error` does not list hidden Payload tags; Term errors are top-level.
- **`Crank.Snapshot.Plain` is fail-closed.** Version 3 is the exact five-key map. Migration is one-step v1→v2→v3. Nested pid/port/ref/fun handles, including map keys and off reason, are path-tagged. Improper lists are tagged, not a `Enum.with_index` crash. Malformed inputs return tagged errors; `wants/2` raise/throw/exit from a valid module propagate. Codec version is not Store CAS version; pending never enters a dump.
- **Deadline timers.** The shell converts `{:after, ms, event}` to a unix-ms deadline (`Clock.unix_ms + ms`) and persists it on the journal. Resume re-arms remaining time; an expired deadline delivers immediately and once. Native unix ms is `System.system_time/1`; monotonic time is not stored. `Crank.Clock.Manual` plus `Crank.Server.sync_clock/1` is the test clock.
- **`transitions/0`.** Optional callback returning `[{state, event_pattern, next_state}]`. `Crank.Transitions.assert_consistent/2` checks declared-versus-actual by driving `turn/3`. `Crank.Transitions.mermaid/1` emits `stateDiagram-v2`. `Crank.Transitions.event_generator/2` and `event_sequence_generator/2` derive StreamData generators from the table.
- **Registry naming.** `name:` is forwarded to `:gen_statem.start_link/4` untouched: atoms become `{:local, name}`; `{:via, Registry, {reg, id}}`, `{:global, _}`, and `{:local, _}` pass through.
- **Transition telemetry.** `[:crank, :transition]` now includes `visit_seq`, `old_state`, and `new_state` (aliases of `from`/`to`). Pure `Crank.turn/2` still emits nothing.
- **Guides.** [Recovery](guides/recovery.md), [Moore](guides/moore.md) (`entered_via:` convention), [Hierarchy](guides/hierarchy.md) (fallthrough idiom; first-class HSM when a consumer exceeds roughly fifteen flat states with duplicated handlers).

## [2.0.0] - 2026-05-04 — Layered purity enforcement

This release operationalises the pure-core discipline through a layered enforcement system: compile-time call-site checks, post-compile topology checks delegated to [Boundary](https://github.com/sasa1977/boundary), runtime tracing under property tests, and type-level guards. Every violation has a stable code in `Crank.Errors.Catalog` and a per-code doc page under `guides/violations/`.

### Requirements

- **OTP 27+ is now required.** `Crank.PurityTrace` uses `:trace.session_create/3` and the surrounding session-scoped tracing API, which is part of the new `:trace` module added in OTP 27. `Crank.Application` raises `CRANK_SETUP_002` at boot if running on OTP < 27. CI matrix runs only OTP 27+. See [`CRANK_SETUP_002`](guides/violations/CRANK_SETUP_002.md).
- **Boundary becomes a hard dependency.** Crank ships with `{:boundary, "~> 0.10"}` so the topology layer is always available. New projects run `mix crank.gen.config` (one-time setup, idempotent) to wire `:crank` into `compilers:`, write the starter Boundary config, and amend `.credo.exs`. See [`CRANK_SETUP_001`](guides/violations/CRANK_SETUP_001.md) and the [Boundary setup guide](guides/boundary-setup.md).

### Added — by stage

- **Foundation (Stage 1).** `Crank.Errors`, `Crank.Errors.Catalog` (22 frozen v1 codes), `Crank.Errors.Violation`, `Crank.Check.Blacklist` (single source of truth for the call-site blacklist, shared between Credo and `@before_compile`), `Crank.Suppressions` (Layer A parser + telemetry).
- **OTP guard (Stage 2).** `Crank.Application` boots with the OTP 27+ check, starts `Crank.TaskSupervisor` for Mode B worker tasks.
- **Static call-site checks (Stage 4).** `Crank.Check.TurnPurity` (Credo, warning-level) and `Crank.Check.CompileTime` (`@before_compile`, hard `CompileError`) are wired into `use Crank`. Both share the blacklist via `Crank.Check.Blacklist`. Source-adjacent `# crank-allow:` comments suppress per Layer A. See [`CRANK_PURITY_001..006`](guides/violations/index.md#call-site-purity-layer-a--source-comment-suppressible).
- **Topology layer (Stages 3, 5, 6).** `Crank.BoundaryIntegration` translates Boundary diagnostics into `Crank.Errors.Violation` structs. `Crank.Domain.Pure` marker module tags first-party helpers as part of the domain. `mix crank.gen.config` writes the starter Boundary config with the `:domain`/`:infrastructure` cut and the third-party classification template. See [`CRANK_DEP_001..003`](guides/violations/index.md#topology-layer-b--boundary-config-suppressible).
- **Runtime layer (Stage 7).** `Crank.PurityTrace` runs `turn/3` in an isolated OTP 27 trace session and reports any blacklist match anywhere in the dynamic call graph. `Crank.PropertyTest.assert_pure_turn/3` integrates this with StreamData so every property test becomes a purity test. See [`CRANK_PURITY_007`](guides/violations/CRANK_PURITY_007.md), [`CRANK_RUNTIME_001`](guides/violations/CRANK_RUNTIME_001.md), [`CRANK_RUNTIME_002`](guides/violations/CRANK_RUNTIME_002.md), [`CRANK_TRACE_001`](guides/violations/CRANK_TRACE_001.md), [`CRANK_TRACE_002`](guides/violations/CRANK_TRACE_002.md).
- **Server resource limits (Stage 8).** `Crank.Server.start_link/3` accepts `:resource_limits`. Mode A applies `:max_heap_size` to the gen_statem. Mode B (`turn_timeout` set) spawns workers under `Crank.TaskSupervisor` with kill-on-timeout via `Task.shutdown(:brutal_kill)` — the only sound preemption pattern on the BEAM for non-yielding callbacks.
- **Type layer (Stage 6).** Macro form `use Crank, states: [...], memory: M` declares the closed state union, generates the typespecs, rejects function/module values in memory or state types at compile time when the memory module's typespec is fetchable (`CRANK_TYPE_002`; the check is best-effort under unfavourable compilation order — when the typespec isn't yet on disk for the host module's `@after_compile` hook, the check is skipped and `[:crank, :typing, :memory_check_deferred]` telemetry fires. A deterministic second-pass via `mix crank.check` is tracked on [ROADMAP](ROADMAP.md)). Warns on returns outside the declared union (`CRANK_TYPE_003`). Links Elixir's native struct-update field rejection into the catalog (`CRANK_TYPE_001`). See the [typing-state-and-memory guide](guides/typing-state-and-memory.md).
- **CI gate and setup task (Stage 9).** `mix crank.check` wraps `mix compile --warnings-as-errors`, `mix credo --strict`, `mix dialyzer`, the Boundary check, and the property-test suite into one command. Exits non-zero on any failure with structured output. `mix crank.gen.config` is the one-time setup task that wires `:crank` into `compilers:`, drops a starter `boundary.exs` template, amends `.credo.exs`, and prints the recommended CI snippet to stdout. Idempotent.
- **Documentation (Stages 10, 11).** Per-code doc pages for every violation under `guides/violations/`. Four new guides: [boundary-setup](guides/boundary-setup.md), [property-testing](guides/property-testing.md), [typing-state-and-memory](guides/typing-state-and-memory.md), [suppressions](guides/suppressions.md). [ROADMAP.md](ROADMAP.md) covers forward-looking work and known gaps.
- **Dogfooding and final coverage (Stages 12, 13).** Every example FSM in `test/support/examples.ex` (`Door`, `Turnstile`, `VendingMachine`, `Order`, `Submission`) runs under `Crank.PropertyTest.assert_pure_turn/3` to exercise the runtime tracing layer end-to-end. `test/fixtures/violations/<CODE>.{exs,txt}` holds one fixture per frozen catalog code; `test/crank/errors/violation_fixtures_test.exs` enforces coverage. End-to-end integration tests under `test/integration/` stage real consumer projects depending on Crank by path and assert the full compile pipeline produces the expected diagnostics.
- **`CRANK_PURITY_002` detection.** The `@before_compile` hook now flags `_ = local_call(...)` discards inside `turn/3` — a static signal that the call exists for side effects, which the blacklist alone cannot reach when the call is local. Suppression follows the standard Layer A `# crank-allow:` mechanism.

### Suppression — three layers, three mechanisms

Each layer observes violations differently, so suppression is layer-specific by design:

- **Layer A (source comments).** `# crank-allow: CODE` followed by `# reason: ...` immediately above the offending line. Silences AST-level violations.
- **Layer B (Boundary config).** `:exceptions` entry naming the from/to module pair plus `reason:`. Silences topology violations.
- **Layer C (programmatic `:allow` opt).** `{module, function, arity, reason: "..."}` entries on `Crank.PropertyTest.assert_pure_turn/3`. Silences runtime trace observations.

Cross-layer attempts (`# crank-allow: CRANK_DEP_001` in source) raise `CRANK_META_004` with a pointer to the right mechanism. See the [Suppressions guide](guides/suppressions.md).

### Known gaps (non-detectable in v1)

The plan defines a precise detection matrix; classes outside it are explicit:

- Trust in third-party library purity (universal floor across all static-purity disciplines).
- Deliberate sabotage of markers.
- Untested code paths for runtime-only categories.
- Compile-time configuration leakage (`Application.compile_env`).
- Reduction-budget enforcement in `Crank.PurityTrace` v1 — `:erlang.system_monitor/2` is VM-global and incompatible with parallel test execution. Tracked on the [ROADMAP](ROADMAP.md).

## [1.1.0] - 2026-04-22

### Added

- `Crank.Wants` — composable builder over `c:Crank.wants/2` tuple types. Pipe-friendly API (`new/0`, `timeout/3`, `timeout/4`, `cancel/2`, `send/3`, `telemetry/4`, `next/2`, `only_if/3`, `merge/2`) produces plain want lists without changing the wire format. Enables shared effect policies across machines.
- `Crank.Turns` — Ecto.Multi analogue for state machines. Pure `%Crank.Turns{}` descriptor accumulates named turns against `%Crank{}` machines, with function-resolved dependencies on prior results. `Crank.Turns.apply/1` executes pure; best-effort sequential, returns `{:ok, results}` or `{:error, name, reason, advanced_so_far}`. `{:stopped_input, reason}` wraps pre-stopped inputs.
- `Crank.Server.Turns` — process-mode executor for the same descriptor. Operates against pids, registered names, or `{name, node}` tuples via `Crank.Server.turn/2`. Uses monitor-based stop detection (`Process.monitor/1` + `:erlang.yield/0` + bounded `receive`) because `Process.alive?/1` is unreliable during `:gen_statem` termination cleanup. `{:server_exit, exit_reason}` wraps caught call exits.

### Fixed

- Typedoc for `{:send, dest, message}` now documents `dest :: pid() | atom() | {atom(), node()}`, matching `Kernel.send/2` and the Server's existing runtime behavior. No behavioral change.

## [1.0.0] - 2026-04-22

Major breaking redesign: Crank is now opinionated Moore, not Mealy. Effects are declared on state arrival (`wants/2`), not on transitions. The API is smaller, the vocabulary is consistent across pure and process modes, and the Moore discipline is enforced structurally — `turn/3` cannot attach effects to edges because the return type has no actions field.

### Changed — breaking

- **Transition callback renamed** `handle/3` / `handle_event/4` → `turn/3`. One callback, no precedence rules, no event type argument.
- **Init callback renamed** `init/1` → `start/1`.
- **State-entry callback replaced**: `on_enter/3` removed. In its place, `wants/2` declares what a state wants on arrival. The signature is `wants(state, memory)` — no old-state argument.
- **New callback** `reading/2` (optional) — what outside callers observe. `Crank.Server.turn/2` auto-replies with this projection.
- **Return shape from `turn/3`** is pure state: `{:next, state, memory}`, `{:stay, memory}`, `:stay`, `{:stop, reason, memory}`. No actions list. Effects move to `wants/2`.
- **Struct renamed** `%Crank.Machine{}` → `%Crank{}`. `Crank.Machine` module removed. Field `data` renamed to `memory`. Field `effects` renamed to `wants`. Field `status` renamed to `engine` with values `:running | {:off, reason}`.
- **User verb renamed** `crank/2` → `turn/2` (and `crank!/2` → `turn!/2`, `can_crank?/2` → `can_turn?/2`). Added `can_turn!/2`. Library name stays Crank.
- **Server API renamed**: `Crank.Server.call/3` → `turn/3` (auto-replies with `reading/2`). `Crank.Server.start_from_snapshot/2` → `Crank.Server.resume/2`. Added `Crank.Server.reading/2` for read-only projection.
- **Persistence simplified**: `from_snapshot/1` and `resume/3` collapsed into a single `resume/1` taking a snapshot map.
- **Want types**: the vocabulary of effects is now `{:after, ms, event}`, `{:next, event}`, `{:send, dest, msg}`, `{:telemetry, name, measurements, metadata}`. Named timeouts, postpone, hibernate, and `:state_timeout` no longer have a direct surface (state timeouts are what `:after` compiles to; other gen_statem escape hatches can be added later if requested).

### Added

- Moore discipline enforced structurally — `turn/3` has no way to declare effects on an edge.
- `can_turn!/2` — asserts a transition is valid, raises if not.
- `reading/2` — canonical projection for external observation. Both `Crank.reading/1` and `Crank.Server.turn/2` use it.
- `Crank.Server.reading/1` — read-only query of current reading. Does not call `turn/3`.
- `engine` field distinguishes the machine's domain state from its lifecycle flag.

### Removed

- `handle_event/4` callback.
- `on_enter/3` callback.
- Actions on transitions (4-tuple `{:next_state, state, data, actions}` return).
- Event type argument — all events arrive at `turn/3` with the same signature.
- `Crank.Machine` module (struct folded into `Crank`).

## [0.3.1] - 2026-04-10

### Added

- `Crank.can_crank?/2` — check whether an event would be handled in the current state without attempting the transition. Returns `true` or `false`. Stopped machines always return `false`.

### Fixed

- Documentation warnings: removed auto-linked references to hidden internal modules, fixed broken cross-document link in the hexagonal architecture guide.

## [0.3.0] - 2026-04-08

### Added

- `Crank.snapshot/1` — captures a machine's module, state, and data as a plain map, ready to serialize and persist.
- `Crank.from_snapshot/1` — rebuilds a machine from a snapshot map without calling `init/1`.
- `Crank.resume/3` — same as `from_snapshot/1` with positional arguments (`module`, `state`, `data`).
- `Crank.Server.start_from_snapshot/2` and `start_from_snapshot/4` — start a supervised `gen_statem` process from a snapshot without calling `module.init/1`.
- `[:crank, :resume]` telemetry event — emitted whenever a machine is restored via `from_snapshot/1`, `resume/3`, or `start_from_snapshot/2`.
- `on_enter/3` suppression on resume — resumed machines do not fire the state-enter callback, because they are resuming, not entering a state for the first time.
- Persistence section in the README covering all three storage strategies: snapshot-per-transition, event sourcing, and hybrid.
- Documentation-wide Feynman-style clarity pass: every `@moduledoc`, `@doc`, and `@typedoc` rewritten for concrete-before-abstract explanations, inline jargon definitions, and shorter single-job paragraphs.

### Changed

- The Server adapter now carries a `suppress_next_enter` flag to support the resume path.
- Hexagonal architecture guide restructured: opens with a working persistence adapter in 20 lines, then explains the pattern.
- README restructured: show working code first, explain after, convince third, reference last.

## [0.2.0] - 2026-04-07

### Added

- `handle/3` callback — simplified signature that drops `event_type`. Primary callback for business logic that works in both pure and process contexts.
- `handle_event/4` takes precedence when both callbacks are defined, enabling mixed usage with a one-line catch-all delegation.
- Runtime dispatch in `Crank.crank/2` and the Server adapter — prefers `handle_event/4` if exported, falls back to `handle/3`.
- Validation accepts `handle/3` or `handle_event/4` (at least one required).
- Error messages reference the correct callback name (`handle/3` vs `handle_event/4`).

### Changed

- `handle_event/4` is now an optional callback (was required). Modules can implement `handle/3` instead.
- `@optional_callbacks` updated to `[handle: 3, handle_event: 4, on_enter: 3]`.
- README rewritten with vending machine example throughout (5 states: Idle, Accepting, Dispensing, MakingChange, OutOfStock).
- README restructured around domain-driven design vocabulary: domain model, domain events, anemic model, making illegal states unrepresentable, hexagonal architecture.
- "Why not just use GenServer?" section leads with the simplicity argument: Crank's pure mode is simpler than GenServer.
- Hexagonal architecture guide rewritten with why-first approach and vending machine examples.
- DESIGN.md updated for `handle/3` callback and vending machine struct-per-state examples.
- Package description updated with "finite state machine (FSM)" search terms.

## [0.1.0] - 2026-04-01

### Added

- `Crank` behaviour with `init/1`, `handle_event/4`, and optional `on_enter/3` callbacks
- `Crank.Machine` struct — pure state machine as data, with parameterized `t(state, data)` type
- `Crank.crank/2` and `Crank.crank!/2` — pure transition functions, pipeline-friendly
- `Crank.new/2` — constructor with module validation
- `Crank.Server` — thin `:gen_statem` adapter with zero extra callbacks
- Server adapter — internal gen_statem implementation
- `Crank.StoppedError` — raised when cranking a stopped machine
- Effects as data — actions stored in `machine.effects`, never executed in pure core
- Telemetry — `[:crank, :transition]` events emitted by Server on every state change
- Arity-4 `handle_event(event_type, event_content, state, data)` — same argument order as gen_statem's `handle_event_function` mode
- Event type passthrough — Server passes gen_statem event types directly to callbacks
- `:internal` event type for pure transitions
- Module validation at init (both `Crank.new/2` and the Server adapter's init)
- Invalid callback return detection with clear error messages
- `Crank.Examples.Door` — minimal example (4 states, 4 events)
- `Crank.Examples.Turnstile` — total example (2 states, 2 events, all combinations handled)
- `Crank.Examples.Order` — complex example (5 states, 8 events, effects, on_enter)
- 19 property-based tests across ~80M random cranks
- 6 doctests on all public API functions
- Full `@type`, `@spec`, and `@typedoc` coverage for Elixir's type future
