# CRANK_PURITY_007 — Transitive impurity observed at runtime

## What triggers this

`Crank.PurityTrace` ran a turn and observed a configured runtime-call-traceable MFA. It may be directly in `turn/3` or deeper in a helper; the trace verdict records the observed MFA, not a reconstructed helper path or source location. The static call-site checks (`CRANK_PURITY_001..006`) see what's lexically in marked pure modules. Runtime tracing supplies executed-path evidence for configured calls that remain traceable after compilation.

```elixir
defmodule MyApp.OrderMachine do
  use Crank
  def turn(:place, %Pending{}, memory) do
    {:next, %Confirmed{id: MyApp.IdGen.next()}, memory}    # looks pure here
  end
end

defmodule MyApp.IdGen do
  def next, do: :erlang.unique_integer()                    # caught at runtime
end
```

The trace fires `CRANK_PURITY_007` naming the observed `:erlang.unique_integer/0`. The failing property event helps locate the path; PurityTrace itself does not claim which helper frame issued it.

## Why it's wrong

The transitive case is the one most likely to slip past code review. `MyApp.IdGen.next/0` looks pure at the call site; only by stepping into the helper does the impurity become visible. `Crank.PurityTrace` mechanises that check for configured calls that the BEAM exposes on the exact worker's executed call stack. Calls made only in spawned child processes are outside that trace session.

The fix has the same shape as the static-layer fixes: lift the impurity out of the helper, or mark the helper with `use Crank.Domain.Pure` and fix the impurity inside it (so the static layer catches it at compile time too). Runtime tracing is not a sandbox: compiler-inlined BIFs can emit no call event, which is why transitive helpers should also opt into the static contract wherever you control their source.

## How to fix

### Wrong

```elixir
defmodule MyApp.IdGen do
  def next, do: :erlang.unique_integer()
end
```

### Right

```elixir
# Option A: sample at the boundary, pass through the event.
defmodule MyApp.OrderMachine do
  def turn({:place, id}, %Pending{}, memory) do
    {:next, %Confirmed{id: id}, memory}
  end
end

# Option B: mark the helper, then make it pure.
defmodule MyApp.IdGen do
  use Crank.Domain.Pure
  def next(seed), do: :erlang.phash2(seed)   # deterministic, takes input
end
```

If the helper is third-party code you can't modify, and the call really is benign for your purposes, classify the app as `:third_party_pure` in Boundary config (see [boundary-setup](../boundary-setup.md)) and use a Layer C `:allow` opt to silence the trace.

## How to suppress at this layer

Layer C — programmatic `:allow` opt on the property test or trace call. Source comments cannot suppress this code; attempting raises `CRANK_META_004`.

```elixir
test "order machine is pure" do
  Crank.PropertyTest.assert_pure_turn(machine, events,
    allow: [
      {Decimal, :_, :_, reason: "trusted pure dependency"}
    ]
  )
end
```

Crank normalises supported exact `System`, `Process`, and `Kernel` wrapper aliases in both `:forbidden_modules` and `:allow`, so a suppression written for `System.system_time/0` matches the emitted `:erlang.system_time/0` event. Known exact aliases or BIFs that compile without any call event are rejected before the callback runs. Whole-module and wildcard entries cover only the runtime-call-traceable surface and must not be treated as a purity proof.

## See also

- [Property testing](../property-testing.md) — how the trace integrates with StreamData.
- [Boundary setup](../boundary-setup.md) — classifying third-party apps.
- [Suppressions](../suppressions.md) — Layer C details.
