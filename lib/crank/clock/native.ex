defmodule Crank.Clock.Native do
  @moduledoc """
  Production clock. Reads `System.monotonic_time(:millisecond)`.
  """
  @behaviour Crank.Clock

  @impl true
  def monotonic(_state), do: System.monotonic_time(:millisecond)
end
