defmodule Crank.Clock do
  @moduledoc """
  Source of monotonic milliseconds for `Crank.Server` deadline conversion.

  The pure core declares durations (`{:after, ms, event}`) and never reads
  the clock. The shell converts a duration to a deadline at first
  interpretation and, when a journal is present, persists that deadline so
  a restart re-arms `max(deadline - now, 0)` rather than the original
  duration.

  `clock` values are `{module, state}` tuples. `Crank.Clock.Native` ignores
  state and reads `System.monotonic_time/1`. `Crank.Clock.Manual` is an
  Agent for tests.
  """

  @type t :: {module(), term()}

  @callback monotonic(clock :: term()) :: integer()

  @doc "Reads monotonic milliseconds from a `{module, state}` clock."
  @spec monotonic(t()) :: integer()
  def monotonic({mod, state}) when is_atom(mod), do: mod.monotonic(state)
end
