defmodule Crank.Clock.Manual do
  @moduledoc """
  Agent-backed clock for tests.

  Advance it with `advance/2` rather than sleeping, then call
  `Crank.Server.sync_clock/1` so the server delivers expired deadlines.
  """
  @behaviour Crank.Clock

  @doc "Starts a clock at `initial` monotonic milliseconds (default `0`)."
  @spec start_link(integer()) :: Agent.on_start()
  def start_link(initial \\ 0) when is_integer(initial) do
    Agent.start_link(fn -> initial end)
  end

  @impl true
  def monotonic(agent), do: Agent.get(agent, & &1)

  @impl true
  def unix_ms(agent), do: monotonic(agent)

  @doc "Advances the clock by `ms` milliseconds."
  @spec advance(Agent.agent(), non_neg_integer()) :: :ok
  def advance(agent, ms) when is_integer(ms) and ms >= 0 do
    Agent.update(agent, &(&1 + ms))
  end

  @doc "Sets the clock to an absolute monotonic millisecond value."
  @spec set(Agent.agent(), integer()) :: :ok
  def set(agent, ms) when is_integer(ms) do
    Agent.update(agent, fn _ -> ms end)
  end
end
