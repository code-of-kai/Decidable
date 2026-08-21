defmodule Crank.Server.EquivalenceTest do
  use ExUnit.Case, async: true

  alias Crank.Examples.Door

  defmodule Stopper do
    @moduledoc false
    use Crank

    @impl true
    def start(_), do: {:ok, :live, %{n: 0}}

    @impl true
    def turn(:tick, :live, m), do: {:stay, %{m | n: m.n + 1}}
    def turn(:go, :live, m), do: {:next, :gone, m}
    def turn(:halt, :live, m), do: {:stop, :planned, m}
    def turn(:halt, :gone, m), do: {:stop, :planned, m}

    @impl true
    def wants(:gone, _), do: [{:after, 60_000, :never}]
    def wants(_, _), do: []
  end

  defp sync_vs_pure(module, args, events) do
    pure =
      Enum.reduce(events, Crank.new(module, args), fn event, m ->
        if match?({:off, _}, m.engine) do
          m
        else
          Crank.turn(m, event)
        end
      end)

    {:ok, pid} = Crank.Server.start_link(module, args)

    Enum.reduce_while(events, :ok, fn event, :ok ->
      try do
        _ = Crank.Server.turn(pid, event)
        {:cont, :ok}
      catch
        :exit, _ -> {:halt, :stopped}
      end
    end)

    {state, %Crank.Server.Adapter{machine: machine, pending: pending}} =
      if Process.alive?(pid) do
        snap = :sys.get_state(pid)
        Crank.Server.stop(pid)
        snap
      else
        {pure.state, %Crank.Server.Adapter{machine: pure, pending: %{}}}
      end

    {pure, state, machine, pending}
  end

  test "next/stay/stop match pure Crank.turn/2 on the sync path" do
    {pure, state, machine, _} = sync_vs_pure(Stopper, [], [:tick, :tick, :go])
    assert pure.state == state
    assert pure.memory == machine.memory
    assert pure.visit_seq == machine.visit_seq
    assert pure.engine == machine.engine
    assert pure.wants == machine.wants
    assert Crank.reading(pure) == Crank.reading(machine)

    {:ok, pid} = Crank.Server.start_link(Stopper, [])
    assert {:live, :running} = Crank.Server.turn_with_engine(pid, :tick)
    {reading, engine} = Crank.Server.turn_with_engine(pid, :halt)
    assert engine == {:off, :planned}
    assert reading == :live
  end

  test "cast path matches pure state, memory, visit_seq" do
    events = [:unlock, :open, :close, :lock]
    pure = Enum.reduce(events, Crank.new(Door), &Crank.turn(&2, &1))
    {:ok, pid} = Crank.Server.start_link(Door, [])
    Enum.each(events, &Crank.Server.cast(pid, &1))
    {state, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    Crank.Server.stop(pid)
    assert pure.state == state
    assert pure.memory == machine.memory
    assert pure.visit_seq == machine.visit_seq
    assert pure.wants == machine.wants
  end

  test "resume then turn matches Crank.resume/1 then Crank.turn/2" do
    live = Door |> Crank.new() |> Crank.turn(:unlock)
    snap = Crank.snapshot(live)
    {:ok, pid} = Crank.Server.resume(snap)
    assert Crank.Server.reading(pid) == Crank.reading(live)
    Crank.Server.turn(pid, :open)
    {state, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    Crank.Server.stop(pid)
    continued = Crank.turn(live, :open)
    assert continued.state == state
    assert continued.memory == machine.memory
    assert continued.visit_seq == machine.visit_seq
  end

  test "replay fold matches a server driven with the same events" do
    events = [:unlock, :open, :close]
    pure = Crank.replay(Door, events)
    {:ok, pid} = Crank.Server.start_link(Door, [])
    Enum.each(events, &Crank.Server.turn(pid, &1))
    {state, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    Crank.Server.stop(pid)
    assert pure.state == state
    assert pure.visit_seq == machine.visit_seq
  end

  defmodule BadReturn do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :s, %{}}
    @impl true
    def turn(:go, :s, _), do: :nope
  end

  test "invalid turn result raises the same ArgumentError as pure mode" do
    assert_raise ArgumentError, ~r/invalid result/, fn ->
      Crank.new(BadReturn) |> Crank.turn(:go)
    end

    Process.flag(:trap_exit, true)
    {:ok, pid} = Crank.Server.start_link(BadReturn, [])
    exit_reason = catch_exit(Crank.Server.turn(pid, :go))
    assert inspect(exit_reason) =~ "invalid result"
  end

  test "Mode B worker runs Crank.turn/2 on a machine value" do
    {:ok, pid} =
      Crank.Server.start_link(Door, [], resource_limits: [turn_timeout: 1_000])

    assert Crank.Server.turn(pid, :unlock) == :unlocked
    {_, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    Crank.Server.stop(pid)
    assert machine.state == :unlocked
    assert machine.visit_seq == 1
  end
end
