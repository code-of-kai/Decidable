# Hierarchy as an idiom

Hierarchical state machines exist because handlers duplicate across states.
A ticket that is `:open`, `:pending_customer`, or `:pending_agent` all
accept `:note` and `:tag`. Copying those clauses three times is the itch
that statecharts scratch.

Crank does not ship a hierarchical engine. Elixir pattern matching already
provides the useful majority: specific state clauses first, then a
catch-all that delegates to a shared parent handler. This guide shows that
idiom, and names the condition under which a real engine becomes justified.

## The fallthrough idiom

Put the specific transitions first. Shared behaviour lives in a function
that the catch-all calls. The catch-all is a parent handler in all but
name.

```elixir
defmodule MyApp.Ticket do
  use Crank

  @active [:open, :pending_customer, :pending_agent]

  @impl true
  def start(opts) do
    {:ok, :open,
     %{
       id: opts[:id],
       notes: [],
       tags: [],
       assignee: opts[:assignee]
     }}
  end

  @impl true
  def turn(:resolve, :open, memory), do: {:next, :resolved, memory}
  def turn(:resolve, :pending_agent, memory), do: {:next, :resolved, memory}

  def turn(:wait_on_customer, :open, memory), do: {:next, :pending_customer, memory}
  def turn(:customer_replied, :pending_customer, memory), do: {:next, :pending_agent, memory}

  def turn(:close, :resolved, memory), do: {:next, :closed, memory}

  # Shared across every active state. Specific clauses above win;
  # this is the parent handler for :note and :tag.
  def turn({:note, body}, state, memory) when state in @active do
    {:stay, %{memory | notes: [body | memory.notes]}}
  end

  def turn({:tag, tag}, state, memory) when state in @active do
    {:stay, %{memory | tags: [tag | memory.tags]}}
  end
end
```

The `when state in @active` guard is the hierarchy. `:closed` does not
accept `:note`, because it is not in `@active`. Adding `:escalated` to
`@active` inherits both handlers without a new clause. That is the same
move UML statecharts make with a superstate, written as Elixir that the
compiler already checks.

Extract the shared body if it grows:

```elixir
def turn({:note, body}, state, memory) when state in @active do
  parent_note(body, state, memory)
end

defp parent_note(body, _state, memory) do
  {:stay, %{memory | notes: [body | memory.notes]}}
end
```

The parent is a function, not a nested machine. There is no exit-up-to-
common-ancestor ordering, no nested entry action, no history state. Those
are the parts of Harel statecharts that this idiom does not give you.

## What you are not getting

David Harel's statecharts ([*Statecharts: A Visual Formalism for Complex
Systems*](https://www.sciencedirect.com/science/article/pii/0167642387900359),
1987) add hierarchy, orthogonality, and broadcast. Miro Samek's Quantum
Platform (see *Practical UML Statecharts in C/C++*) implements the
run-to-completion kernel those semantics need: exit actions fire from the
source up to the least common ancestor, then entry actions fire down to
the target, in a defined order.

That is a heavy permanent contract. Crank would have to specify it, test
it, and keep it stable for every consumer. Pattern matching already covers
the case that actually shows up in Elixir codebases: "these states share
these handlers."

## When a real engine becomes justified

Build first-class hierarchy when a real consumer machine exceeds roughly
fifteen flat states with duplicated handlers, and not before.

At that size the `@active` list and the `when state in @active` guards
stop being a local convenience and become a second, informal machine that
reviewers have to keep in their heads. That is the moment to study Harel
and Samek and to design an engine, rather than to grow another clause.

Until then, write the fallthrough. It is the hierarchy you already have.
