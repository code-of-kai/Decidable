defmodule Crank.Persistence.TermTest do
  use ExUnit.Case, async: true

  alias Crank.Persistence.Term

  test "prefix is reported in the order the caller passed" do
    pid = self()

    assert {:error, {:runtime_handle, [:engine, :off], ^pid}} =
             Term.portable(pid, [:engine, :off])

    assert {:error, {:runtime_handle, [:machine_id], ^pid}} = Term.portable(pid, [:machine_id])
  end

  test "nested steps append after the caller prefix" do
    pid = self()
    assert {:error, {:runtime_handle, [:memory, :k], ^pid}} = Term.portable(%{k: pid}, [:memory])

    assert {:error, {:improper_list, [:pending, {:tail, 1}], :tail}} =
             Term.portable([:ok | :tail], [:pending])
  end
end
