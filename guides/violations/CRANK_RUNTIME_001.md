# CRANK_RUNTIME_001 — Heap exhaustion during turn

## What triggers this

A traced or Mode-B supervised `turn/3` allocated past the configured `:max_heap_size` cap. The BEAM kills the worker and Crank reports the violation.

- In `Crank.PurityTrace` (test/dev): the worker process the trace runs in hits its heap limit.
- In `Crank.Server` (Mode B, `turn_timeout` configured): the worker spawned by `Crank.TaskSupervisor` hits its heap limit and exits, the gen_statem reports `CRANK_RUNTIME_001` and crashes.

In `Crank.Server` Mode A (`max_heap_size` without `turn_timeout`), the cap is on the gen_statem process itself. The BEAM kills that process directly; there is no surviving observer that can translate the death into a structured `CRANK_RUNTIME_001` report.

```elixir
def turn(:expand, %Building{}, memory) do
  giant = Enum.reduce(1..1_000_000_000, [], &[&1 | &2])    # blows past max_heap_size
  {:next, %Built{data: giant}, memory}
end
```

## Why it's wrong

A pure `turn/3` should not produce unbounded allocations. Either the algorithm has a bug (an off-by-one creating a runaway accumulator), or the data shape is wrong (you're materialising a stream that should stay lazy), or the work genuinely doesn't belong in `turn/3` (move it to an adapter).

The cap is a backstop, not a budget. If you're hitting it during normal operation, the right fix is to bound the allocation in the algorithm — not to raise the cap. Raising the cap on a leaky algorithm just delays the same crash.

## How to fix

### Wrong

```elixir
def turn(:expand, %Building{} = state, memory) do
  full = Enum.to_list(memory.stream)
  {:next, %Built{data: full}, memory}
end
```

### Right

```elixir
# Keep the stream lazy; consume at the boundary, not in turn/3.
def turn(:expand, %Building{}, memory) do
  {:next, %Built{}, memory}
end

# Adapter on [:crank, :transition] reads memory.stream lazily and writes incrementally.
```

If raising the cap really *is* the right answer (a domain that genuinely needs more memory), do it explicitly at `Crank.Server.start_link/3`:

```elixir
Crank.Server.start_link(MyMachine, init_args,
  resource_limits: [max_heap_size: 200_000_000]
)
```

## How to resolve at this layer

This outcome is not suppressible. Layer C `:allow` matches call MFAs and cannot match a heap kill. Source comments also cannot suppress this code; attempting raises `CRANK_META_004`.

```elixir
test "computation that needs the larger heap" do
  Crank.PropertyTest.assert_pure_turn(machine, events,
    max_heap_size: 200_000_000
  )
end
```

## See also

- [Property testing](../property-testing.md).
- [`CRANK_RUNTIME_002`](CRANK_RUNTIME_002.md) — turn timeout.
- [Suppressions](../suppressions.md) — Layer C details.
