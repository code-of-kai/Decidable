defmodule Crank.Clock.Native do
  @moduledoc """
  Production clock.

  `unix_ms/1` is `System.system_time(:millisecond)` and is what the shell
  persists as a deadline. `monotonic/1` is `System.monotonic_time(:millisecond)`
  and is not stored.
  """
  @behaviour Crank.Clock

  @impl true
  def monotonic(_state), do: System.monotonic_time(:millisecond)

  @impl true
  def unix_ms(_state), do: System.system_time(:millisecond)
end
