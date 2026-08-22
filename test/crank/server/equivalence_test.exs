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

  defp live_machine(pid) do
    {state, %Crank.Server.Adapter{machine: machine}} = :sys.get_state(pid)
    assert state == machine.state
    machine
  end

  test "next/stay match the complete live machine struct" do
    events = [:tick, :tick, :go]
    pure = Enum.reduce(events, Crank.new(Stopper), &Crank.turn(&2, &1))
    {:ok, pid} = Crank.Server.start_link(Stopper, [])
    Enum.each(events, &Crank.Server.turn(pid, &1))
    machine = live_machine(pid)
    Crank.Server.stop(pid)
    assert machine == pure
  end

  test "stop replies {:off, reason} and the process exits" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Crank.Server.start_link(Stopper, [])
    ref = Process.monitor(pid)
    assert {:live, :running} = Crank.Server.turn_with_engine(pid, :tick)
    {reading, engine} = Crank.Server.turn_with_engine(pid, :halt)
    assert engine == {:off, :planned}
    assert reading == :live
    assert_receive {:DOWN, ^ref, :process, ^pid, :planned}, 5_000
  end

  test "cast path matches pure state, memory, visit_seq" do
    events = [:unlock, :open, :close, :lock]
    pure = Enum.reduce(events, Crank.new(Door), &Crank.turn(&2, &1))
    {:ok, pid} = Crank.Server.start_link(Door, [])
    Enum.each(events, &Crank.Server.cast(pid, &1))
    machine = live_machine(pid)
    Crank.Server.stop(pid)
    assert machine == pure
  end

  test "resume then turn matches Crank.resume/1 then Crank.turn/2" do
    live = Door |> Crank.new() |> Crank.turn(:unlock)
    snap = Crank.snapshot(live)
    {:ok, pid} = Crank.Server.resume(snap)
    assert Crank.Server.reading(pid) == Crank.reading(live)
    Crank.Server.turn(pid, :open)
    machine = live_machine(pid)
    Crank.Server.stop(pid)
    assert machine == Crank.turn(live, :open)
  end

  test "replay fold matches a server driven with the same events" do
    events = [:unlock, :open, :close]
    pure = Crank.replay(Door, events)
    {:ok, pid} = Crank.Server.start_link(Door, [])
    Enum.each(events, &Crank.Server.turn(pid, &1))
    machine = live_machine(pid)
    Crank.Server.stop(pid)
    assert machine == pure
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
    machine = live_machine(pid)
    Crank.Server.stop(pid)
    assert machine.state == :unlocked
    assert machine.visit_seq == 1
  end

  defmodule StopOnStart do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:stop, :nope}
    @impl true
    def turn(_, _, m), do: {:stay, m}
  end

  defmodule BoomOnStart do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: raise("start boom")
    @impl true
    def turn(_, _, m), do: {:stay, m}
  end

  defmodule BoomWants do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{}}
    @impl true
    def turn(:go, :idle, m), do: {:next, :hot, m}
    @impl true
    def wants(:hot, _), do: raise("wants boom")
    def wants(_, _), do: []
  end

  test "start {:stop, reason} is {:error, reason}, not a wrapped ArgumentError" do
    Process.flag(:trap_exit, true)
    assert {:error, :nope} = Crank.Server.start_link(StopOnStart, [])
  end

  test "raised start/1 is not classified as bad_start_result" do
    Process.flag(:trap_exit, true)
    result = Crank.Server.start_link(BoomOnStart, [])
    refute match?({:error, {:bad_start_result, _}}, result)
    assert match?({:error, %RuntimeError{message: "start boom"}}, result)
  end

  defmodule OffResumeSend do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{dest: nil}}
    @impl true
    def turn(_, _, m), do: {:stay, m}

    @impl true
    def wants(:idle, %{dest: dest}) when not is_nil(dest), do: [{:send, dest, :armed}]
    def wants(_, _), do: []
  end

  test "resume of an off snapshot stops before telemetry or arming" do
    Process.flag(:trap_exit, true)
    dest = self()
    handler = "off-resume-#{inspect(dest)}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :telemetry.attach(
      handler,
      [:crank, :resume],
      fn _, _, metadata, pid ->
        if metadata.module == OffResumeSend, do: send(pid, :resume_tel)
      end,
      dest
    )

    off = %{
      module: OffResumeSend,
      state: :idle,
      memory: %{dest: dest},
      visit_seq: 0,
      engine: {:off, :done}
    }

    assert {:error, {:already_off, :done}} = Crank.Server.resume(off)
    refute_received :resume_tel
    refute_received :armed
  end

  test "resume of a module missing turn/3 fails in Crank.resume/1" do
    Process.flag(:trap_exit, true)

    result =
      Crank.Server.resume(%{module: String, state: :locked, memory: %{}})

    assert {:error, %ArgumentError{message: message}} = result
    assert message =~ "missing turn/3"
    refute match?({:error, {:bad_module, _}}, result)
  end

  defmodule BoomReading do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :idle, %{}}
    @impl true
    def turn(:go, :idle, m), do: {:next, :hot, m}
    @impl true
    def reading(:hot, _), do: raise("reading boom")
    def reading(state, _), do: state
  end

  defmodule StopThenBoomWants do
    @moduledoc false
    use Crank
    @impl true
    def start(_), do: {:ok, :live, %{halted: false}}
    @impl true
    def turn(:halt, :live, m), do: {:stop, :planned, %{m | halted: true}}

    @impl true
    def wants(:live, %{halted: true}), do: raise("wants after stop")
    def wants(_, _), do: []
  end

  defp attach_filtered(event, module, tag) do
    parent = self()
    handler = "#{tag}-#{inspect(parent)}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :telemetry.attach(
      handler,
      event,
      fn _, _, metadata, _ ->
        if metadata.module == module, do: send(parent, {tag, metadata})
      end,
      nil
    )

    handler
  end

  test "wants/2 raise after turn does not emit transition telemetry" do
    Process.flag(:trap_exit, true)
    attach_filtered([:crank, :transition], BoomWants, :transition_tel)
    attach_filtered([:crank, :exception], BoomWants, :exception_tel)

    {:ok, pid} = Crank.Server.start_link(BoomWants, [])
    exit_reason = catch_exit(Crank.Server.turn(pid, :go))
    assert inspect(exit_reason) =~ "wants boom"
    refute_received {:transition_tel, _}
    assert_received {:exception_tel, meta}
    assert meta.state == :idle
    assert meta.memory == %{}
    assert meta.event == :go
  end

  test "reading/2 raise after a completed turn does not emit transition or exception telemetry" do
    Process.flag(:trap_exit, true)
    attach_filtered([:crank, :transition], BoomReading, :transition_tel)
    attach_filtered([:crank, :exception], BoomReading, :exception_tel)

    {:ok, pid} = Crank.Server.start_link(BoomReading, [])
    exit_reason = catch_exit(Crank.Server.turn(pid, :go))
    assert inspect(exit_reason) =~ "reading boom"
    refute_received {:transition_tel, _}
    refute_received {:exception_tel, _}
  end

  test "wants raise after stop supersedes stop and exception metadata is the source machine" do
    Process.flag(:trap_exit, true)
    attach_filtered([:crank, :transition], StopThenBoomWants, :transition_tel)
    attach_filtered([:crank, :exception], StopThenBoomWants, :exception_tel)

    {:ok, pid} = Crank.Server.start_link(StopThenBoomWants, [])
    ref = Process.monitor(pid)
    exit_reason = catch_exit(Crank.Server.turn(pid, :halt))
    assert inspect(exit_reason) =~ "wants after stop"
    refute match?({:off, :planned}, exit_reason)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{message: "wants after stop"}, _}}
    refute_received {:transition_tel, _}
    assert_received {:exception_tel, meta}
    assert meta.state == :live
    assert meta.memory == %{halted: false}
    assert meta.event == :halt
    assert meta.kind == :error
  end
end
