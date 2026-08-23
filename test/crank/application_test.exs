defmodule Crank.ApplicationTest do
  use ExUnit.Case, async: true

  describe "Crank.TaskSupervisor lifecycle" do
    test "Crank.TaskSupervisor is registered after application start" do
      pid = Process.whereis(Crank.TaskSupervisor)
      assert is_pid(pid)
      assert Process.alive?(pid)
    end

    test "Crank.TaskSupervisor restarts if killed" do
      original_pid = Process.whereis(Crank.TaskSupervisor)
      ref = Process.monitor(original_pid)
      Process.exit(original_pid, :kill)

      # Wait for the down message
      receive do
        {:DOWN, ^ref, :process, ^original_pid, _reason} -> :ok
      after
        1000 -> flunk("Crank.TaskSupervisor did not die")
      end

      # OTP supervision should restart it
      :timer.sleep(50)
      new_pid = Process.whereis(Crank.TaskSupervisor)
      assert is_pid(new_pid)
      assert new_pid != original_pid
    end
  end
end
