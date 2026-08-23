# CRANK_DEP_005 — Runtime use of a compile-time-only dependency

## What triggers this

Boundary's post-compile graph check found a **runtime** reference to a boundary that is declared as a **compile-time** dependency:

```elixir
defmodule MyApp.PriceMath do
  use Crank.Domain.Pure          # injects deps: [{Crank, :compile}]

  # `use Crank.Domain.Pure` needs Crank at compile time — that is granted.
  # Calling into Crank when the function runs is a different dependency.
  def turns(machine), do: Crank.Turns.count(machine)     # CRANK_DEP_005
end
```

A dependency written as `{SomeBoundary, :compile}` grants exactly one thing: the right to expand its macros, reference its aliases, and expand its structs while *your* module is being compiled. It does not grant the right to call it when your code runs.

## Why it's wrong

Compile-time and runtime dependencies have different consequences. A compile-time dependency disappears once your BEAM files exist; a runtime dependency has to be present, started, and correct in production, and it drags its own failure modes into your process.

`use Crank.Domain.Pure` deliberately injects only `{Crank, :compile}`, because expanding the macro is the whole of what the helper needs. That default is what lets a nested pure helper live under an ancestor boundary that grants `{Crank, :compile}` and nothing more. Silently widening it to a runtime grant would hand every pure helper a standing licence to call into the framework at runtime — and would defeat the ancestor's narrower grant.

## How to fix

### Right — declare the runtime dependency you actually want

```elixir
defmodule MyApp.PriceMath do
  use Crank.Domain.Pure, deps: [Crank]      # runtime grant, deliberately

  def turns(machine), do: Crank.Turns.count(machine)
end
```

An explicit `deps: [Crank]` replaces the injected compile-only grant, so the ancestor boundary must grant runtime `Crank` as well.

### Right — or keep the reference at compile time

Move the call behind data the caller passes in, so the helper stays a pure function of its arguments:

```elixir
defmodule MyApp.PriceMath do
  use Crank.Domain.Pure

  def turns(count) when is_integer(count), do: count
end
```

## See also

- [Boundary setup](../boundary-setup.md) — wiring the topology layer.
- [`CRANK_DEP_001`](CRANK_DEP_001.md) — the target boundary is not a dependency at all.
- [`CRANK_DEP_004`](CRANK_DEP_004.md) — the dependency exists, but the module is private to it.
- [Hexagonal Architecture](../hexagonal-architecture.md).
