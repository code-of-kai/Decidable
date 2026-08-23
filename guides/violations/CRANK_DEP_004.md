# CRANK_DEP_004 — Reference to a module the boundary does not export

## What triggers this

Boundary's post-compile graph check found a reference whose target boundary *is* a declared dependency, but whose target module is not on that boundary's `exports:` list.

```elixir
defmodule MyApp.PriceMath do
  use Crank.Domain.Pure, deps: [Crank.PurityTrace]

  # Crank.PurityTrace is a declared dep, but Coordinator is private to it.
  def sessions, do: Crank.PurityTrace.Coordinator.sessions()   # CRANK_DEP_004
end
```

This is **not** a domain-touches-infrastructure error. The dependency itself was granted; only this particular module is private to the boundary that owns it. Crank reports it under its own code precisely so the message does not send you looking for an architectural violation that is not there.

## Why it's wrong

A boundary's `exports:` list is its public API. Everything else is an implementation detail its owner is free to rename, restructure, or delete. A reference to a non-exported module compiles today and breaks on the next refactor of code you do not own — the same failure mode as depending on a private function, but at module granularity.

The distinction matters for the fix, too. `CRANK_DEP_001` is fixed by *removing* the dependency (move the effect into an adapter). `CRANK_DEP_004` is usually fixed by *keeping* the dependency and going through the front door.

## How to fix

### Wrong

```elixir
defmodule MyApp.Report do
  use Crank.Domain.Pure, deps: [MyApp.Billing]

  # Billing.Ledger is internal to the Billing boundary.
  def total(id), do: MyApp.Billing.Ledger.sum(id)
end
```

### Right — call the public API

```elixir
defmodule MyApp.Report do
  use Crank.Domain.Pure, deps: [MyApp.Billing]

  def total(id), do: MyApp.Billing.total(id)
end
```

### Right — or export the module, if you own that boundary

```elixir
defmodule MyApp.Billing do
  use Boundary, deps: [], exports: [Ledger]
end
```

Export deliberately: every exported module is a promise about a name you now have to keep.

## How to suppress at this layer

Layer B — Boundary configuration. Source comments cannot suppress this code; attempting raises `CRANK_META_004`. Prefer exporting the module or calling the public API; a suppression here records a dependency on someone else's internals.

## See also

- [Boundary setup](../boundary-setup.md) — wiring the topology layer.
- [`CRANK_DEP_001`](CRANK_DEP_001.md) — the target boundary is not a dependency at all.
- [`CRANK_DEP_005`](CRANK_DEP_005.md) — the dependency exists, but only for compile time.
- [Suppressions](../suppressions.md) — Layer B details.
