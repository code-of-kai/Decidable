defmodule Crank.Transitions do
  @moduledoc """
  Introspection over an optional `c:Crank.transitions/0` table.

  Pattern-matched `turn/3` clauses cannot be recovered reliably from the
  outside; static AST extraction is brittle and is not attempted. A machine
  that wants to be diagrammed, fuzzed from its own declaration, or probed
  by review tooling declares the table as data.

  Declared-versus-actual consistency is enforced by tests
  (`assert_consistent/2`), not by the compiler.

  Event patterns are plain terms:

    * an atom or other literal matches only itself
    * `:_` matches any event
    * `{tag, :_}` matches a 2-tuple with head `tag`
    * longer tuples may use `:_` in any position
  """

  @typedoc "One declared transition: `{from_state, event_pattern, to_state}`."
  @type entry :: {state :: term(), event_pattern :: term(), next_state :: term()}

  @doc "Returns `module.transitions/0`. Raises if the callback is missing."
  @spec table(module()) :: [entry()]
  def table(module) when is_atom(module) do
    Code.ensure_loaded(module)

    if function_exported?(module, :transitions, 0) do
      module.transitions()
    else
      raise ArgumentError,
            "#{inspect(module)} does not implement transitions/0"
    end
  end

  @doc """
  Checks the declared table against reality by driving `turn/3`.

  Every declared transition must be exercisable from a reachable instance of
  its source state. Any transition that actually occurs under `probe_events`
  (or, if omitted, under the declared patterns themselves) and is not in the
  table is flagged.

  Options:

    * `:start` - args for `Crank.new/2`. Default `[]`.
    * `:samples` - map of event pattern to concrete event used to exercise
      wildcards. Default synthesizes `0` for `:_` slots.
    * `:probe_events` - extra concrete events used to hunt undeclared
      transitions. Default is the sampled declared events.

  Returns `:ok` or raises `ExUnit.AssertionError` when ExUnit is loaded,
  otherwise `ArgumentError`.
  """
  @spec assert_consistent(module(), keyword()) :: :ok
  def assert_consistent(module, opts \\ []) when is_atom(module) do
    entries = table(module)
    start_args = Keyword.get(opts, :start, [])
    samples = Keyword.get(opts, :samples, %{})
    initial = Crank.new(module, start_args)

    declared_events = Enum.map(entries, &sample_event(&1, samples))

    probe_events =
      Keyword.get(opts, :probe_events, declared_events) |> Enum.uniq()

    reached = walk_declared(module, initial, entries, samples, MapSet.new())

    missing =
      for {from, pattern, to} = entry <- entries,
          not MapSet.member?(reached, {from, pattern, to}),
          do: entry

    unless missing == [] do
      flunk_consistent(
        "#{inspect(module)} declared transitions that could not be exercised: #{inspect(missing)}"
      )
    end

    undeclared = hunt_undeclared(module, initial, entries, probe_events)

    unless undeclared == [] do
      flunk_consistent(
        "#{inspect(module)} reached undeclared transitions: #{inspect(undeclared)}"
      )
    end

    :ok
  end

  @doc """
  Renders `module.transitions/0` as a Mermaid `stateDiagram-v2` document.

  The start state is taken from a fresh `Crank.new/2` (using `:start` opts).
  """
  @spec mermaid(module(), keyword()) :: String.t()
  def mermaid(module, opts \\ []) when is_atom(module) do
    entries = table(module)
    start_args = Keyword.get(opts, :start, [])
    initial = Crank.new(module, start_args)
    start_name = mermaid_state(initial.state)

    lines =
      [
        "stateDiagram-v2",
        "    [*] --> #{start_name}"
      ] ++
        Enum.map(entries, fn {from, pattern, to} ->
          "    #{mermaid_state(from)} --> #{mermaid_state(to)} : #{mermaid_event(pattern)}"
        end)

    Enum.join(lines, "\n") <> "\n"
  end

  @doc """
  A StreamData generator of concrete events drawn from `module.transitions/0`.

  Requires `:stream_data`. Wildcards are sampled via `:samples` (same as
  `assert_consistent/2`).
  """
  @spec event_generator(module(), keyword()) :: term()
  def event_generator(module, opts \\ []) when is_atom(module) do
    ensure_stream_data!()
    samples = Keyword.get(opts, :samples, %{})

    events =
      module
      |> table()
      |> Enum.map(&sample_event(&1, samples))
      |> Enum.uniq()

    if events == [] do
      raise ArgumentError, "#{inspect(module)}.transitions/0 is empty"
    end

    # apply/3 so this module compiles when :stream_data is not a dependency.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(StreamData, :member_of, [events])
  end

  @doc """
  A StreamData generator of event sequences drawn from the declared table.

  Options are forwarded to `event_generator/2`. `:max_length` (default 50)
  caps sequence length.
  """
  @spec event_sequence_generator(module(), keyword()) :: term()
  def event_sequence_generator(module, opts \\ []) when is_atom(module) do
    ensure_stream_data!()
    {max_length, gen_opts} = Keyword.pop(opts, :max_length, 50)
    events = event_generator(module, gen_opts)
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(StreamData, :list_of, [events, [max_length: max_length]])
  end

  @doc "True if `event` matches the declared `pattern`."
  @spec matches?(term(), term()) :: boolean()
  def matches?(:_, _event), do: true
  def matches?(pattern, event) when pattern == event, do: true

  def matches?(pattern, event)
      when is_tuple(pattern) and is_tuple(event) and
             tuple_size(pattern) == tuple_size(event) do
    pattern
    |> Tuple.to_list()
    |> Enum.zip(Tuple.to_list(event))
    |> Enum.all?(fn {p, e} -> matches?(p, e) end)
  end

  def matches?(_pattern, _event), do: false

  defp walk_declared(_module, initial, entries, samples, _reached) do
    bfs_declared([initial], MapSet.new(), MapSet.new(), entries, samples)
  end

  defp bfs_declared([], reached, _seen, _entries, _samples), do: reached

  defp bfs_declared([machine | rest], reached, seen, entries, samples) do
    if MapSet.size(seen) >= 32 do
      reached
    else
      bfs_declared_one(machine, rest, reached, seen, entries, samples)
    end
  end

  defp bfs_declared_one(machine, rest, reached, seen, entries, samples) do
    key = {machine.state, machine.memory}

    if MapSet.member?(seen, key) do
      bfs_declared(rest, reached, seen, entries, samples)
    else
      seen = MapSet.put(seen, key)

      {reached, rest} =
        Enum.reduce(entries, {reached, rest}, &exercise_declared(&1, &2, machine, samples))

      bfs_declared(rest, reached, seen, entries, samples)
    end
  end

  defp hunt_undeclared(_module, initial, entries, probe_events) do
    declared = MapSet.new(entries)
    hunt([initial], MapSet.new(), [], entries, probe_events, declared)
  end

  defp hunt([], _seen, found, _entries, _probe_events, _declared), do: Enum.uniq(found)

  defp hunt([machine | rest], seen, found, entries, probe_events, declared) do
    if MapSet.size(seen) >= 32 do
      Enum.uniq(found)
    else
      hunt_one(machine, rest, seen, found, entries, probe_events, declared)
    end
  end

  defp hunt_one(machine, rest, seen, found, entries, probe_events, declared) do
    key = {machine.state, machine.memory}

    if MapSet.member?(seen, key) do
      hunt(rest, seen, found, entries, probe_events, declared)
    else
      seen = MapSet.put(seen, key)

      {found, rest} =
        Enum.reduce(
          probe_events,
          {found, rest},
          &exercise_probe(&1, &2, machine, entries, declared)
        )

      hunt(rest, seen, found, entries, probe_events, declared)
    end
  end

  defp exercise_declared({from, pattern, to} = entry, {acc, frontier}, machine, samples) do
    event = sample_event(entry, samples)

    with true <- states_match?(machine.state, from),
         true <- Crank.can_turn?(machine, event),
         next = Crank.turn(machine, event),
         true <- states_match?(next.state, to) do
      {MapSet.put(acc, {from, pattern, to}), [next | frontier]}
    else
      _ -> {acc, frontier}
    end
  end

  defp exercise_probe(event, {acc, frontier}, machine, entries, declared) do
    if Crank.can_turn?(machine, event) do
      next = Crank.turn(machine, event)

      acc =
        if stay_or_declared?(declared, machine.state, event, next.state, entries) do
          acc
        else
          [{machine.state, event_pattern_of(event, entries), next.state} | acc]
        end

      {acc, [next | frontier]}
    else
      {acc, frontier}
    end
  end

  defp stay_or_declared?(declared, from, event, to, entries) do
    Enum.any?(entries, fn {f, pattern, t} ->
      states_match?(from, f) and states_match?(to, t) and matches?(pattern, event)
    end) or MapSet.member?(declared, {from, event, to})
  end

  defp event_pattern_of(event, entries) do
    case Enum.find(entries, fn {_f, pattern, _t} -> matches?(pattern, event) end) do
      {_f, pattern, _t} -> pattern
      nil -> event
    end
  end

  defp sample_event({_from, pattern, _to}, samples) do
    cond do
      Map.has_key?(samples, pattern) -> samples[pattern]
      is_atom(pattern) or is_number(pattern) or is_binary(pattern) -> pattern
      true -> materialize(pattern)
    end
  end

  defp materialize(:_), do: 0

  defp materialize(pattern) when is_tuple(pattern) do
    pattern
    |> Tuple.to_list()
    |> Enum.map(&materialize/1)
    |> List.to_tuple()
  end

  defp materialize(other), do: other

  defp states_match?(actual, declared), do: actual == declared

  defp mermaid_state(state) when is_atom(state), do: Atom.to_string(state)

  defp mermaid_state(%mod{}) do
    mod |> Module.split() |> List.last()
  end

  defp mermaid_state(other), do: inspect(other)

  defp mermaid_event(:_), do: "*"
  defp mermaid_event(pattern) when is_atom(pattern), do: Atom.to_string(pattern)

  defp mermaid_event(pattern) when is_tuple(pattern) do
    case Tuple.to_list(pattern) do
      [tag | _rest] when is_atom(tag) -> Atom.to_string(tag)
      _ -> inspect(pattern)
    end
  end

  defp mermaid_event(other), do: inspect(other)

  defp ensure_stream_data! do
    unless Code.ensure_loaded?(StreamData) do
      raise ArgumentError,
            "Crank.Transitions event generators require the :stream_data dependency"
    end
  end

  defp flunk_consistent(message) do
    if Code.ensure_loaded?(ExUnit.Assertions) do
      ExUnit.Assertions.flunk(message)
    else
      raise ArgumentError, message
    end
  end
end
