# Recovery: journal, snapshots, replay, deadlines

Paid effects and refund windows cannot be "best effort." A process that
crashes and restarts from a snapshot will re-interpret the current state's
`wants/2`. Without a fired-marker, those wants fire again. Without a deadline,
a 60-second timeout that had 5 seconds left re-arms for the full 60.

This guide is the recovery story. The pure core stays pure: it never reads
the clock, never writes a journal, never opens a table. Identity is
computed from data. The shell (`Crank.Server`) is where time and
persistence live.

## Effect identity

Every `:next` increments `machine.visit_seq` in the pure core. Because the
core is deterministic, replaying the same event list reproduces the same
visit numbers.

Effect identity is `{machine_id, visit_seq, digest(want)}`. A later genuine
re-entry of the same state is a new visit and SHOULD fire. A replayed visit
is the same identity and must not.

If one visit declares two identical wants, the identities collide. Crank
raises. That is a caller error, not a fold to paper over.

Completions enter the machine as ordinary events. The recommended
convention is `{:done, effect_id, result}`. The core does not require that
shape; it is a convention so sagas and adapters have a name to match on.

## The journal (fired-marker)

`Crank.Journal` is a process-local fired-marker, not an outbox and not the
durability port. `record_fired/2` and `fired?/2` are the contract.
`put_deadline/3` / `get_deadline/2` persist timeout deadlines next to those
markers. `prune_through/3` drops visits **strictly before** a snapshotted
sequence so the current visit is not re-fired on resume.

Crash-safe recovery is `Crank.Recovery.Store`: one `commit/5` of snapshot
plus the complete ordered live pending list. Codec version on
`Crank.Snapshot.Plain` is not the Store CAS version. Pending never enters
`Snapshot.dump/1`. `Crank.Snapshot.Payload` is the callback-free five-key
gate Store and Plain share: atom module, no `wants/2`, no runtime handles
in the snapshot or in persisted want payloads. `Store.ETS` creates with `:ets.insert_new/2` and updates
with `:ets.select_replace/2`; lookup-then-insert is not CAS. A `nil` store
is `{:error, :no_store}`, not `:not_found`. `Crank.Server.Durable` is the
process that compare-and-sets this Store.

`Crank.Journal.ETS` is the in-memory reference implementation. The table is
owned by whoever called `new/1`, so it survives a Server crash inside one
BEAM. A durable store belongs under Recovery, not a second Journal impl
pretending to be an outbox.

`Crank.Server` consults the journal before interpreting each want and
records after firing. Record-then-fire is at-most-once. Fire-then-record is
at-least-once. The default is at-least-once, because silent loss is worse
than a detectable duplicate. Pass `delivery: :at_most_once` to flip it.

```elixir
journal = Crank.Journal.ETS.new()

{:ok, pid} =
  Crank.Server.start_link(MyApp.VendingMachine, [price: 75],
    journal: journal,
    id: "vm-001"
  )
```

Pass the same `journal:` and `id:` to `Crank.Server.resume/2`.

## Snapshots and blessed replay

`Crank.snapshot/1` is the portable map: module, state, memory, `visit_seq`,
and `engine`. `Crank.resume/1` hydrates it. A snapshot written before
`visit_seq` existed loads at `0`. A snapshot written before `engine` existed
loads as `:running`. This map is what `Crank.Recovery.Store` commits.

That map is not versioned. For code changes, implement `Crank.Snapshot`:

```elixir
@callback dump(machine) :: {:ok, {version, term}} | {:error, reason}
@callback load({version, term}) :: {:ok, machine} | {:error, reason}
@callback migrate(old_version, term) :: {:ok, term} | {:error, reason}
```

This is the same idea as `:gen_statem`'s `code_change/4` and as Ecto
migrations: a machine saved under version 1 loads under version 3 by
folding `migrate/2` one step at a time (v1→v2, then v2→v3).
`Crank.Snapshot.Plain` is the default dump: version 3 is the exact
five-key map; version 2 migrates by filling `engine: :running`; version 1
fills `visit_seq: 0` only, then the v2 step. Malformed shape, version,
module, and runtime-handle inputs return tagged errors. A valid module
whose `wants/2` raises, throws, or exits still propagates. A future
version is `{:unsupported_version, n}`. The facade rejects an impl that
returns a raw dump or a non-`%Crank{}` load.
`Crank.Recovery.Snapshot.ETS` stores dumped terms for tests. The library
does not choose a durable engine.

`Crank.replay/3` is the blessed event-sourcing fold:

```elixir
machine = Crank.replay(MyApp.VendingMachine, events)
# equivalent to Enum.reduce(events, Crank.new(module), &Crank.turn/2)
```

It is pure. It fires nothing. Replaying the same events twice yields
identical machines, including `visit_seq`.

Production recovery is snapshot plus tail-replay:

```elixir
{:ok, machine} = Crank.Snapshot.load(dumped)
machine = Crank.replay(MyApp.VendingMachine, events_after_snapshot, from: Crank.snapshot(machine))
```

Hand the journal the same boundary: replayed visits are already recorded,
so they are suppressed; post-snapshot visits fire.

## Deadlines, not durations

The pure core still declares `{:after, 60_000, :timeout_refund}`. It cannot
read the clock.

The shell converts that duration to a unix-ms deadline
(`Clock.unix_ms + ms`) at first interpretation and persists it on the
journal. On `resume/2` it re-arms `max(deadline - now, 0)`. An
already-expired deadline delivers the event immediately and once. OTP
timers take that remaining duration. Monotonic time is not stored: it
does not survive a BEAM restart.

The duration is measured from first arrival in the state (the visit), not
from process start. A server that restarts 55 seconds into a 60-second
window has 5 seconds left, not 60.

Tests inject a clock instead of sleeping:

```elixir
{:ok, clock} = Crank.Clock.Manual.start_link(0)

{:ok, pid} =
  Crank.Server.start_link(MyMachine, [],
    journal: journal,
    id: :m,
    clock: clock
  )

Crank.Clock.Manual.advance(clock, 55_000)
Crank.Server.sync_clock(pid)
```

`Crank.Clock.Native` is the production clock (`unix_ms` is
`System.system_time/1`). The pure core never sees it.
