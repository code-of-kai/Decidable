# The Moore discipline

Crank is a Moore machine: outputs are a function of the state, not of the
edge that arrived there. `turn/3` computes the next state. `wants/2`
declares what that state wants on arrival. There is no hook for attaching
an effect to a transition.

This is load-bearing. Effect identity (see [Recovery](recovery.md)) is a
set-membership check against a visit of a state. If wants depended on the
edge, identity would depend on history the snapshot does not capture.

## When a want seems to need the arriving edge

The usual slip: "on resume I want to emit a different telemetry event than
on a fresh start, but both land in `%Prompting{}`." That feels like a
Mealy output. The honest Moore fix is that the state struct is missing a
field.

```elixir
defmodule Prompting do
  defstruct [:entered_via]
end

def turn(:resume, %Idle{}, memory) do
  {:next, %Prompting{entered_via: :resume}, memory}
end

def turn(:submit, %Idle{}, memory) do
  {:next, %Prompting{entered_via: :submit}, memory}
end

def wants(%Prompting{entered_via: via}, memory) do
  [{:telemetry, [:app, :prompting], %{}, %{via: via, id: memory.id}}]
end
```

`entered_via:` is path-dependence stored as state. The want still reads
only `(state, memory)`. Replay still reproduces it. A snapshot still
round-trips it. You did not attach an effect to an edge; you made the
path part of the state, which is what Moore requires.

If the field would only exist to pick an effect, and never to change
future transitions, that is a signal the effect belongs outside the
machine: persist it from `[:crank, :transition]` metadata instead.

## Observation is not semantics

Logging and metrics genuinely are edge events: they want `from`, `to`,
and the triggering event. Putting that in `wants/2` would make the
machine Mealy. Putting it in `turn/3` would break purity.

`Crank.Server` therefore emits `[:crank, :transition]` on every state
change, with metadata `{module, old_state, event, new_state, visit_seq}`
(plus the historical `from`/`to`/`memory` keys). `:telemetry` is the
ecosystem standard (Phoenix, Ecto). There is no Crank-specific
subscription mechanism.

Pure-mode `Crank.turn/2` emits nothing. The channel is an observation of
the adapter, not part of the machine's semantics. A test of the domain
folds `turn/2` and asserts on state; a test of operations attaches a
telemetry handler and asserts on edges.

```elixir
:telemetry.attach(
  "prompt-metrics",
  [:crank, :transition],
  fn _event, _measurements, %{module: MyApp.Ticket} = meta, _config ->
    Stats.increment("ticket.transition",
      from: meta.old_state,
      to: meta.new_state,
      visit: meta.visit_seq
    )
  end,
  nil
)
```
