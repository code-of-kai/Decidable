defmodule Crank.PurityTrace.SessionExtractionTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crank.PurityTrace

  test "PurityTrace public functions are exactly the facade exports" do
    assert PurityTrace.__info__(:functions) == [
             default_forbidden_targets: 0,
             trace_pure: 1,
             trace_pure: 2
           ]
  end
end
