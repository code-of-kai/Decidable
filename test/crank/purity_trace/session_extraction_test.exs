defmodule Crank.PurityTrace.SessionExtractionTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crank.PurityTrace
  alias Crank.PurityTrace.Session

  @rand_only [:rand]

  test "PurityTrace public functions are exactly the three facade exports" do
    funs = PurityTrace.__info__(:functions)

    assert {:default_forbidden_targets, 0} in funs
    assert {:trace_pure, 1} in funs
    assert {:trace_pure, 2} in funs
    refute {:trace, 1} in funs
    refute {:trace, 2} in funs
    refute {:trace_reduce, 4} in funs
  end

  test "Session is an unexported internal module with trace/2" do
    assert {:module, Session} = Code.ensure_loaded(Session)
    assert {:trace, 2} in Session.__info__(:functions)
    refute {:trace_reduce, 4} in Session.__info__(:functions)
  end

  test "Session.trace/2 matches PurityTrace.trace_pure/2 on a pure fun" do
    opts = [forbidden_modules: @rand_only]

    assert {:ok, 2, []} = PurityTrace.trace_pure(fn -> 1 + 1 end, opts)
    assert {:ok, 2, []} = Session.trace(fn -> 1 + 1 end, opts)
  end

  test "Session.trace/2 matches PurityTrace.trace_pure/2 on rand impurity" do
    opts = [forbidden_modules: @rand_only]

    assert {:impurity, vs1, _t1} =
             PurityTrace.trace_pure(fn -> :rand.uniform() end, opts)

    assert {:impurity, vs2, _t2} =
             Session.trace(fn -> :rand.uniform() end, opts)

    assert Enum.any?(vs1, &(&1.code == "CRANK_PURITY_007" and &1.violating_call.module == :rand))
    assert Enum.any?(vs2, &(&1.code == "CRANK_PURITY_007" and &1.violating_call.module == :rand))
  end
end
