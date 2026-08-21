defmodule Crank.ServerTelemetryTest do
  use ExUnit.Case, async: true

  defmodule Door do
    use Crank

    @impl true
    def start(_), do: {:ok, :locked, %{}}

    @impl true
    def turn(:unlock, :locked, m), do: {:next, :unlocked, m}
    def turn(:lock, :unlocked, m), do: {:next, :locked, m}
    def turn(:open, :unlocked, m), do: {:next, :opened, m}
  end

  test "one [:crank, :transition] per state change with visit_seq and old/new state" do
    ref = make_ref()
    parent = self()
    handler_id = "test-transition-meta-#{inspect(ref)}"

    :telemetry.attach(
      handler_id,
      [:crank, :transition],
      fn _event, _measurements, metadata, _ ->
        if metadata.module == Door, do: send(parent, {ref, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, pid} = Crank.Server.start_link(Door, [])
    Crank.Server.turn(pid, :unlock)

    # Match on this test's module: other async cases also emit [:crank, :transition].
    assert_receive {^ref, %{module: Door} = meta}, 1_000
    assert meta.from == :locked
    assert meta.to == :unlocked
    assert meta.old_state == :locked
    assert meta.new_state == :unlocked
    assert meta.event == :unlock
    assert meta.visit_seq == 1

    Crank.Server.turn(pid, :open)
    assert_receive {^ref, %{module: Door} = meta2}, 1_000
    assert meta2.from == :unlocked
    assert meta2.to == :opened
    assert meta2.visit_seq == 2

    :telemetry.detach(handler_id)
    Crank.Server.stop(pid)
  end

  test "pure-mode Crank.turn/2 emits zero [:crank, :transition] events" do
    ref = make_ref()
    parent = self()
    handler_id = "test-pure-silent-#{inspect(ref)}"

    :telemetry.attach(
      handler_id,
      [:crank, :transition],
      fn _event, _measurements, metadata, _ ->
        if metadata.module == Door, do: send(parent, {ref, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    _ =
      Door
      |> Crank.new()
      |> Crank.turn(:unlock)
      |> Crank.turn(:open)

    refute_received {^ref, _}
    :telemetry.detach(handler_id)
  end
end
