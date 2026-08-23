# Property testing

This guide describes the canonical Crank pattern for verifying purity: pure-mode `Crank.turn/2` paired with StreamData and runtime tracing. Every property test becomes a purity test for free.

## What property testing buys you

Crank's enforcement story has three layers:

1. **Static call-site checks** — Credo (warning) and `@before_compile` (error) walk every `turn/3` body and reject calls to known-impure modules.
2. **Topology checks** — Boundary rejects domain → infrastructure references at the dependency-graph level.
3. **Runtime tracing** — `Crank.PurityTrace` watches configured calls that the BEAM exposes to call tracing on the exact worker's executed call stack. Calls made only by spawned children are outside that session.

The first two are static. They miss everything that depends on values computed at runtime — dynamic dispatch, calls into helpers whose body the static checks don't see, and side effects buried two levels deep in third-party code.

The third closes much of that gap *for tested execution paths*. Property tests dramatically expand "tested" — generating hundreds or thousands of event sequences from a small generator definition. Some compiled BIFs emit no call-trace event, so runtime tracing is a diagnostic rather than a sandbox; the static and topology layers remain required. Combine all three and you get high-coverage verification with little additional code.

## Generators from `transitions/0`

If the module declares `c:Crank.transitions/0`, you do not have to hand-write the event generator. `Crank.Transitions.event_sequence_generator/2` derives a StreamData generator of legal event sequences from that table, and `Crank.Transitions.assert_consistent/2` checks the table against `turn/3`.

```elixir
property "vending machine stays pure under declared events" do
  check all events <- Crank.Transitions.event_sequence_generator(MyApp.VendingMachine,
                   max_length: 50,
                   samples: %{
                     {:coin, :_} => {:coin, 25},
                     {:select, :_} => {:select, "A3"}
                   }) do
    machine = Crank.new(MyApp.VendingMachine, price: 75)
    Crank.PropertyTest.assert_pure_turn(machine, events)
  end
end
```

Wildcards in the table (`{:coin, :_}`) need `:samples` so the generator has a concrete event to emit. Declared-versus-actual consistency is a test, not a compiler check.

## The canonical pattern

```elixir
defmodule MyApp.OrderMachineTest do
  use ExUnit.Case
  use ExUnitProperties

  alias MyApp.OrderMachine

  property "order machine stays pure across arbitrary event sequences" do
    check all events <- list_of(order_event(), max_length: 50) do
      machine = Crank.new(OrderMachine, tenant_id: "test-tenant")

      Crank.PropertyTest.assert_pure_turn(machine, events)
    end
  end

  defp order_event do
    one_of([
      tuple({constant(:add_item), item()}),
      constant(:price),
      constant(:place),
      constant(:cancel)
    ])
  end

  defp item do
    fixed_map(%{
      sku: string(:alphanumeric, min_length: 1),
      qty: positive_integer()
    })
  end
end
```

Read it top-down: a generator produces an arbitrary list of order events, the test starts a fresh machine, and `assert_pure_turn/3` runs the sequence under a trace. If an event reaches a configured runtime-call-traceable target — directly in `turn/3` or transitively — the test fails with a `Crank.Errors.Violation` naming the observed MFA. The property failure identifies the offending generated event; the call trace does not reconstruct a source path.

## What `assert_pure_turn/3` does

```elixir
@spec assert_pure_turn(Crank.t(), term() | [term()], keyword()) :: Crank.t()
def assert_pure_turn(machine, events, opts \\ [])
```

The helper:

1. Starts a per-call Guardian with a paused worker and an independent deadline sentinel.
2. Opens an isolated OTP 27+ trace session in the Coordinator's private Vault.
3. Arms the runtime-observable entries derived from `Crank.Check.Blacklist`, Crank's explicit runtime targets, and the session-scoped cold-module prefix tracker.
4. Attaches the exact worker before the Guardian arms its deadline and admits the event sequence.
5. Runs the events through `Crank.turn/2` synchronously inside the worker.
6. Requires worker death, confirmed trace delivery, and a terminal deadline outcome before accepting the verdict.
7. Before a normal return, closes the ledger entry, destroys the owned session, and joins the per-call Guardian; cleanup failure fails closed. The Coordinator and Vault are long-lived services.

Each call has a separately owned session and ledger entry. Parallel property tests use separate OTP 27+ trace sessions, and Crank serialises the trace-control operations that OTP does not make concurrency-safe. VM-global atom-count observation and ambient code loading are not isolated, so use the opt-in atom check sequentially and interpret cold-loading evidence accordingly.

## Reading a failure

When `assert_pure_turn/3` fails, the failure message is a `Crank.Errors` pretty-printed violation:

```
error: [CRANK_PURITY_007] Crank purity-enforcement violation

  Why: move the effect to an adapter; mark controlled helpers with Crank.Domain.Pure for static checks
  Context: Runtime trace observed :erlang.unique_integer/0 during traced turn

  Fix: telemetry-as-want or wants/2 declaration
    Wrong:
      MyApp.IdGen.next()    # calls :erlang.unique_integer
    Right:
      Sample the ID at the boundary; pass it via the event payload.

  See: https://hexdocs.pm/crank/CRANK_PURITY_007.html
```

The relevant pieces:

- **The code** (`CRANK_PURITY_007`) tells you which discipline was broken; click through to the doc page for the full treatment.
- **The context** names the specific runtime MFA observed. PurityTrace does not claim a source location or helper path; use the failing event and ordinary debugging tools to find the caller.
- **The shrunk input** appears below in StreamData's standard failure block — the minimal event sequence that still triggers the impurity.

## Determinism and shrinking

StreamData reproduces the generated input from the same seed and generator. Crank expects the same verdict and shrunk input only when the callback is deterministic, the loaded-code and ambient runtime state are equivalent, configured limits are non-binding, and any VM-global atom check runs sequentially. Trace ordering remains scheduler-dependent and is not part of the contract.

If equivalent controlled runs produce different verdicts or shrunk inputs, report it. Otherwise first rule out callback nondeterminism, timeout pressure, concurrent atom creation, and cold code loading rather than attributing every variation to Crank or to the machine alone.

## Per-machine generator patterns

For machines whose events depend on the current state, build a stateful generator. The standard pattern interleaves a generator step with a turn step:

```elixir
property "vending machine stays pure under realistic flows" do
  check all script <- vending_script() do
    machine = Crank.new(MyApp.VendingMachine, price: 100)
    Crank.PropertyTest.assert_pure_turn(machine, script)
  end
end

defp vending_script do
  bind(integer(0..10), fn count ->
    list_of(vending_event(), length: count)
  end)
end

defp vending_event do
  one_of([
    tuple({constant(:coin), integer(5..100)}),
    tuple({constant(:select), string(:alphanumeric, min_length: 2, max_length: 3)}),
    constant(:dispensed),
    constant(:refund)
  ])
end
```

Note the script is a flat list — the property test feeds it through `Crank.turn/2` which handles unhandled events by raising `FunctionClauseError`, just like in production. If your generator can produce events your machine doesn't handle, that's a meaningful test outcome: either add the clause or constrain the generator to valid events.

## Trapping unhandled events

Sometimes a property's purpose is to verify that the *handled* events all stay pure, and you don't care about whether unhandled ones crash. Wrap the call:

```elixir
property "all handled events keep the machine pure" do
  check all event <- order_event() do
    machine = Crank.new(MyApp.OrderMachine, tenant_id: "t")

    if Crank.can_turn?(machine, event) do
      Crank.PropertyTest.assert_pure_turn(machine, [event])
    end
  end
end
```

`Crank.can_turn?/2` checks whether the event would match a clause without actually firing it. Skipping unhandled events keeps the property focused on purity rather than coverage.

## Negative fixtures

Every catalog code has at least one negative fixture in `test/fixtures/violations/` that *should* fire it. These exist for two reasons:

1. **Snapshot tests** of `Crank.Errors.format_pretty/1` use them to verify the error rendering is stable.
2. **Integration tests** of `mix crank.check` use them to verify CI gates fail on real violations.

If you're contributing a new check, add the negative fixture alongside the new code. The catalog test (`test/crank/errors/catalog_test.exs`) enforces that every code has both a doc page and a fixture path.

## Programmatic suppression (Layer C)

Some configured call observations are deliberate. A `Decimal.add/2` call may reach a process-dictionary helper but still fall inside a project's reviewed trust boundary. The Layer C `:allow` opt filters creation of `CRANK_PURITY_007` for matching MFAs:

```elixir
Crank.PropertyTest.assert_pure_turn(machine, events,
  allow: [
    {Decimal, :_, :_, reason: "trusted pure dependency"},
    {SomeLib, :pure_helper, 2, reason: "verified pure in upstream issue #42"}
  ]
)
```

Each entry is `{module, function, arity, opts}`; `:_` matches any value. The `:reason` opt is required — see [Suppressions](suppressions.md) for the full mechanism.

For supported exact `System`, `Process`, `Kernel`, `Node`, and `Port` wrapper entries, Crank normalises both the forbidden target and the suppression to the MFA emitted by the VM. For example, `{System, :system_time, 0}` matches `{:erlang, :system_time, 0}`, and `Port.list/0` matches `:erlang.ports/0`. Wrappers that remain observable as wrappers keep their public identity; notably, `Process.info/1..2` is not collapsed into the high-noise raw `:erlang.process_info/1..2` target. Known exact targets that compile without a call event are rejected before the callback runs. Whole-module and wildcard entries cover only functions that remain call-traceable after compilation; they are not a purity proof.

The default runtime set includes observable send, spawn, monitor, topology,
timer, and process-addressing calls. Crank masks only the authenticated
`:erlang.send/2` that returns the worker result; sends made by the callback
remain visible. The `receive` special form emits no call-MFA event and is
therefore enforced only by the static `Crank.Domain.Pure` and `use Crank`
checks.

Layer C declarations are scoped per-call. They do not leak into other tests or modify global state. Matching calls remain in the returned trace; only violation creation is filtered. `[:crank, :suppression]` telemetry records each active declaration per traced step, whether or not a matching call occurs.

## Aliased infra modules (`MyApp.Repo`, `MyApp.Mailer`, …)

The default `:forbidden_modules` list is derived from `Crank.Check.Blacklist` and covers the canonical names (`Repo`, `Ecto`, `HTTPoison`, `Tesla`, `Finch`, `Req`, `Swoosh`, `Bamboo`, `Mailer`, `Oban`, `Logger`, `File`). Canonical prefix modules loaded for the first time inside the callback are covered by a session-scoped `:on_load` pattern. If your app uses an aliased module (`MyApp.Repo` instead of `Repo`), the runtime trace still doesn't see it by default — the canonical name predicate cannot infer application-specific aliases.

Two ways to close this gap:

1. **Rely on Boundary** (preferred). Keep first-party adapters such as `MyApp.Repo` in the application's `:infrastructure` boundary while the `:domain` boundary remains closed. Boundary then rejects domain → `MyApp.Repo` references topologically, so the runtime trace does not have to catch every site. `:third_party_impure` is for external OTP applications, not first-party modules.

2. **Add required runtime targets per test**:

```elixir
Crank.PropertyTest.assert_pure_turn(machine, events,
  additional_forbidden_modules: [MyApp.Repo, MyApp.Mailer]
)
```

Use `:additional_forbidden_modules` for this case. It retains the default cold-prefix tracker and fails before the turn if an added target cannot be armed. `:forbidden_modules` is a complete override; copying `default_forbidden_targets/0` into it disables the private cold-load tracker that only the implicit/additive default path installs.

The static call-site checks (`Crank.Check.TurnPurity` and `Crank.Check.CompileTime`) match by string-prefix, so they catch `MyApp.Repo` without configuration. Only the runtime layer needs the explicit aliasing.

## Resource limits

`assert_pure_turn/3` runs the worker with a heap cap and a timeout. Defaults: 10MB heap, 1000ms timeout. Override per call:

```elixir
Crank.PropertyTest.assert_pure_turn(machine, events,
  max_heap_size: 200_000_000,
  timeout: 30_000
)
```

If the worker blows past either limit, the test fails with `CRANK_RUNTIME_001` (heap) or `CRANK_RUNTIME_002` (timeout). For tight loops, an independent high-priority sentinel kills the exact worker generation from outside; a same-process timer could not preempt non-yielding code.

## Putting it together

Every Crank example FSM ships with an `assert_pure_turn` property test. The pattern below scales to any machine:

```elixir
defmodule MyApp.OrderMachineTest do
  use ExUnit.Case
  use ExUnitProperties

  property "order machine stays pure across arbitrary event sequences" do
    check all events <- list_of(order_event(), max_length: 100) do
      MyApp.OrderMachine
      |> Crank.new(tenant_id: "tenant-#{:rand.uniform(1000)}")
      |> Crank.PropertyTest.assert_pure_turn(events)
    end
  end

  property "order totals never go negative" do
    check all events <- list_of(order_event(), max_length: 100) do
      machine =
        MyApp.OrderMachine
        |> Crank.new(tenant_id: "test")
        |> Crank.PropertyTest.assert_pure_turn(events)

      assert is_nil(machine.memory.total) or Decimal.compare(machine.memory.total, 0) != :lt
    end
  end
end
```

Two properties: purity, and a domain invariant. Same generator. Same machine. Same setup cost.

## See also

- [Hexagonal Architecture](hexagonal-architecture.md) — the boundary that makes pure tests possible.
- [Suppressions](suppressions.md) — Layer C in detail.
- [Boundary setup](boundary-setup.md) — the topology layer property testing complements.
- Violation pages: [CRANK_PURITY_007](violations/CRANK_PURITY_007.md), [CRANK_RUNTIME_001](violations/CRANK_RUNTIME_001.md), [CRANK_RUNTIME_002](violations/CRANK_RUNTIME_002.md), [CRANK_TRACE_001](violations/CRANK_TRACE_001.md), [CRANK_TRACE_002](violations/CRANK_TRACE_002.md).
