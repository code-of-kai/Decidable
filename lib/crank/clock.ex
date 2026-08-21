defmodule Crank.Clock do
  @moduledoc """
  Time source for `Crank.Server` deadline conversion.

  The pure core declares durations (`{:after, ms, event}`) and never reads
  the clock. The shell converts a duration to a unix-ms deadline at first
  interpretation and, when a journal is present, persists that deadline so
  a restart re-arms `max(deadline - now, 0)` rather than the original
  duration. OTP timers still take that remaining duration, not a raw
  deadline.

  Unix milliseconds are portable across a BEAM restart. Monotonic
  milliseconds are not.

  `clock` values are `{module, state}` tuples. `Crank.Clock.Native` reads
  `System.system_time/1` for unix ms and `System.monotonic_time/1` for
  monotonic ms. `Crank.Clock.Manual` is an Agent for tests; both readings
  are the test counter.
  """

  @type t :: {module(), term()}

  @callback monotonic(clock :: term()) :: integer()
  @callback unix_ms(clock :: term()) :: integer()

  @optional_callbacks unix_ms: 1

  @doc "Reads monotonic milliseconds from a `{module, state}` clock."
  @spec monotonic(t()) :: integer()
  def monotonic({mod, state}) when is_atom(mod), do: mod.monotonic(state)

  @doc """
  Reads unix milliseconds. Falls back to `monotonic/1` when the impl
  does not define `unix_ms/1`.

  `function_exported?/3` is false for a module that is not yet loaded, so
  this loads first. Otherwise Native's first `unix_ms/1` is mistaken for
  monotonic-only and persisted deadlines are garbage.
  """
  @spec unix_ms(t()) :: integer()
  def unix_ms({mod, state}) when is_atom(mod) do
    Code.ensure_loaded(mod)

    if function_exported?(mod, :unix_ms, 1) do
      mod.unix_ms(state)
    else
      mod.monotonic(state)
    end
  end
end
