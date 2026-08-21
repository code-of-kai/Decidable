defmodule Crank.ClockTest do
  use ExUnit.Case, async: true

  alias Crank.Clock
  alias Crank.Clock.Manual
  alias Crank.Clock.Native
  alias Crank.Journal
  alias Crank.Journal.ETS
  alias Crank.Server.Effects

  test "Native unix_ms tracks System.system_time, not monotonic_time" do
    clock = {Native, nil}
    unix = Clock.unix_ms(clock)
    mono = Clock.monotonic(clock)
    now = System.system_time(:millisecond)

    assert abs(unix - now) < 1_000
    assert unix > 1_700_000_000_000
    assert mono < unix
  end

  test "Manual unix_ms and monotonic are the test counter" do
    {:ok, agent} = Manual.start_link(10)
    clock = {Manual, agent}
    assert Clock.unix_ms(clock) == 10
    assert Clock.monotonic(clock) == 10
    Manual.advance(agent, 5)
    assert Clock.unix_ms(clock) == 15
  end

  test "Native timeout deadlines stored on the journal are unix ms" do
    journal = ETS.new()
    clock = {Native, nil}
    want = {:after, 1_000, :t}
    id = Journal.effect_id(:m, 1, want)

    {_actions, _pending} =
      Effects.interpret([want], %{
        journal: journal,
        id: :m,
        visit_seq: 1,
        delivery: :at_least_once,
        clock: clock
      })

    assert {:ok, deadline} = Journal.get_deadline(journal, id)
    now = System.system_time(:millisecond)
    assert abs(deadline - (now + 1_000)) < 1_000
  end
end
