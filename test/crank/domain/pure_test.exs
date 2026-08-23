defmodule Crank.Domain.PureTest do
  use ExUnit.Case, async: true

  alias Crank.Domain.Pure

  describe "use Crank.Domain.Pure" do
    test "tags the module with a Boundary persisted attribute (type :strict)" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.SimpleHelper do
        use Crank.Domain.Pure

        def double(x), do: x * 2
      end
      """)

      assert %{opts: opts} = boundary_attribute(Crank.Domain.PureTest.SimpleHelper)
      assert Keyword.get(opts, :type) == :strict
      # `Crank` is auto-added so the macro-injected references
      # (`Crank`, `Crank.Check.CompileTime`) don't trip Boundary's strict-mode
      # external-dep check — and it is added as a COMPILE-TIME grant, because
      # expanding the macro is all a pure helper needs. A runtime grant would
      # also be wider than an ancestor's `{Crank, :compile}` can cover.
      assert Keyword.get(opts, :deps) == [{Crank, :compile}]
      assert Keyword.get(opts, :exports) == []
    after
      :code.purge(Crank.Domain.PureTest.SimpleHelper)
      :code.delete(Crank.Domain.PureTest.SimpleHelper)
    end

    test "passes :boundary_deps through to the Boundary attribute" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.WithDeps do
        use Crank.Domain.Pure, boundary_deps: [Crank]

        def hello, do: :ok
      end
      """)

      assert %{opts: opts} = boundary_attribute(Crank.Domain.PureTest.WithDeps)
      assert Crank in Keyword.get(opts, :deps)
      refute {Crank, :compile} in Keyword.get(opts, :deps)
    after
      :code.purge(Crank.Domain.PureTest.WithDeps)
      :code.delete(Crank.Domain.PureTest.WithDeps)
    end

    test "applies the Crank.Check.CompileTime AST blacklist to every function body" do
      module_source = """
      defmodule Crank.Domain.PureTest.ImpureHelper do
        use Crank.Domain.Pure

        def now, do: DateTime.utc_now()
      end
      """

      assert_raise CompileError, ~r/CRANK_PURITY_004/, fn ->
        Code.eval_string(module_source)
      end
    end

    test "diagnostic names a declared pure function rather than turn/3" do
      module_source = """
      defmodule Crank.Domain.PureTest.ScopedDiagnostic do
        use Crank.Domain.Pure

        def timestamp, do: DateTime.utc_now()
      end
      """

      error =
        assert_raise CompileError, fn ->
          Code.eval_string(module_source)
        end

      assert error.description =~ "inside a `Crank.Domain.Pure` function"
      assert error.description =~ "timestamp/0"
      refute error.description =~ "inside turn/3"
      assert error.description =~ "Why:"
      assert error.description =~ "Fix:"
    end

    test "private functions are also walked by the AST blacklist" do
      module_source = """
      defmodule Crank.Domain.PureTest.ImpurePrivateHelper do
        use Crank.Domain.Pure

        def compute(x), do: with_log(x)
        defp with_log(x) do
          _ = Logger.info("computing")
          x
        end
      end
      """

      assert_raise CompileError, ~r/CRANK_PURITY_003/, fn ->
        Code.eval_string(module_source)
      end
    end

    test "an impure call hidden in a local macro fails compilation" do
      module_source = ~S"""
      defmodule Crank.Domain.PureTest.MacroHidden do
        use Crank.Domain.Pure

        defmacrop now, do: quote(do: DateTime.utc_now())

        def stamp, do: now()
      end
      """

      # A macro body is the module's own AST. Without walking it, wrapping any
      # blacklisted call in a one-line local macro defeats every static check
      # while the module still advertises itself as domain-pure.
      assert_raise CompileError, ~r/CRANK_PURITY_004/, fn ->
        Code.eval_string(module_source)
      end
    end

    test "an impure default argument fails compilation" do
      module_source = ~S"""
      defmodule Crank.Domain.PureTest.ImpureDefault do
        use Crank.Domain.Pure

        def expire(item, now \\ DateTime.utc_now()), do: {item, now}
      end
      """

      # The clock-injection idiom: evaluated on every call that omits the
      # argument, but it lives in the head rather than the body.
      assert_raise CompileError, ~r/CRANK_PURITY_004/, fn ->
        Code.eval_string(module_source)
      end
    end

    test "NEGATIVE CONTROL: a macro generating pure code compiles" do
      Code.eval_string(~S"""
      defmodule Crank.Domain.PureTest.PureMacro do
        use Crank.Domain.Pure

        defmacrop double(x), do: quote(do: unquote(x) * 2)

        def quadruple(x), do: double(double(x))
      end
      """)

      assert apply(Crank.Domain.PureTest.PureMacro, :quadruple, [3]) == 12
    after
      :code.purge(Crank.Domain.PureTest.PureMacro)
      :code.delete(Crank.Domain.PureTest.PureMacro)
    end

    test "NEGATIVE CONTROL: a pure default argument compiles" do
      Code.eval_string(~S"""
      defmodule Crank.Domain.PureTest.PureDefault do
        use Crank.Domain.Pure

        def with_tax(amount, rate \\ 0.2), do: amount * (1 + rate)
      end
      """)

      assert apply(Crank.Domain.PureTest.PureDefault, :with_tax, [100.0]) == 120.0
    after
      :code.purge(Crank.Domain.PureTest.PureDefault)
      :code.delete(Crank.Domain.PureTest.PureDefault)
    end

    test "pure helper module compiles cleanly" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.CleanHelper do
        use Crank.Domain.Pure

        def with_tax(amount, rate), do: amount * (1 + rate)
        def round_to(amount, places) do
          factor = :math.pow(10, places)
          Float.round(amount * factor) / factor
        end
      end
      """)

      assert function_exported?(Crank.Domain.PureTest.CleanHelper, :with_tax, 2)
    after
      :code.purge(Crank.Domain.PureTest.CleanHelper)
      :code.delete(Crank.Domain.PureTest.CleanHelper)
    end

    test "sets the @__crank_domain_pure__ marker attribute" do
      probe = Crank.Domain.PureTest.MarkerProbe

      {result, _} =
        Code.eval_string("""
        defmodule #{inspect(probe)} do
          use Crank.Domain.Pure

          def add(a, b), do: a + b

          @marker_probe Module.get_attribute(__MODULE__, :__crank_domain_pure__)
          def marker, do: @marker_probe
        end

        #{inspect(probe)}.marker()
        """)

      assert result == true
    after
      :code.purge(Crank.Domain.PureTest.MarkerProbe)
      :code.delete(Crank.Domain.PureTest.MarkerProbe)
    end

    test "build_boundary_opts/1 builds the expected options (Crank auto-added to deps)" do
      assert [type: :strict, deps: [{Crank, :compile}], exports: []] =
               Pure.build_boundary_opts([])

      assert [type: :strict, deps: [{Crank, :compile}, Foo], exports: [Bar]] =
               Pure.build_boundary_opts(boundary_deps: [Foo], boundary_exports: [Bar])

      assert [type: :strict, deps: [{Crank, :compile}, Foo], exports: [Bar]] =
               Pure.build_boundary_opts(deps: [Foo], exports: [Bar])

      assert [type: :relaxed, deps: [{Crank, :compile}], exports: []] =
               Pure.build_boundary_opts(type: :relaxed)

      # Crank is not duplicated when the user explicitly lists it, in any
      # spelling — and the user's mode wins over the injected default.
      assert [type: :strict, deps: [Crank], exports: []] =
               Pure.build_boundary_opts(boundary_deps: [Crank])

      assert [type: :strict, deps: [{Crank, :compile}], exports: []] =
               Pure.build_boundary_opts(deps: [{Crank, :compile}])

      assert [type: :strict, deps: [{Crank, :runtime}, Foo], exports: []] =
               Pure.build_boundary_opts(deps: [{Crank, :runtime}, Foo])
    end

    test "the injected Crank grant is compile-only for helpers and runtime for FSMs" do
      # The asymmetry is the point: `use Crank.Domain.Pure` needs Crank only to
      # expand its own macro, while a `use Crank` FSM runs inside Crank.
      assert [type: :strict, deps: [{Crank, :compile}], exports: []] =
               Pure.build_boundary_opts([], :compile)

      assert [type: :strict, deps: [Crank], exports: []] =
               Pure.build_boundary_opts([], :runtime)

      # And the FSM macro is what asks for the runtime grant.
      assert %{opts: opts} = boundary_attribute(Crank.Examples.Door)
      assert Keyword.get(opts, :deps) == [Crank]
    end

    test "an explicit deps: [Crank] on a helper widens the grant to runtime" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.RuntimeGrantHelper do
        use Crank.Domain.Pure, deps: [Crank]

        def ok, do: :ok
      end
      """)

      assert %{opts: opts} = boundary_attribute(Crank.Domain.PureTest.RuntimeGrantHelper)
      assert Keyword.get(opts, :deps) == [Crank]
    after
      :code.purge(Crank.Domain.PureTest.RuntimeGrantHelper)
      :code.delete(Crank.Domain.PureTest.RuntimeGrantHelper)
    end

    test "rejects ambiguous standard and compatibility Boundary options" do
      assert_raise ArgumentError, ~r/use only one of :deps or :boundary_deps/, fn ->
        Pure.build_boundary_opts(deps: [Foo], boundary_deps: [Bar])
      end

      assert_raise ArgumentError, ~r/use only one of :exports or :boundary_exports/, fn ->
        Pure.build_boundary_opts(exports: [Foo], boundary_exports: [Bar])
      end
    end
  end

  describe "use Crank emits the same Boundary tag" do
    test "Crank.Examples.Door has a Boundary persisted attribute" do
      assert %{opts: opts} = boundary_attribute(Crank.Examples.Door)
      assert Keyword.get(opts, :type) == :strict
      assert Keyword.get(opts, :deps) == [Crank]
    end

    test "Crank.Examples.VendingMachine has a Boundary persisted attribute" do
      assert %{opts: opts} = boundary_attribute(Crank.Examples.VendingMachine)
      assert Keyword.get(opts, :type) == :strict
    end
  end

  describe "__crank_domain__ marker — tamper-resistant" do
    # Codex review #3 (2026-05-06) flagged that a non-accumulating
    # marker could be downgraded by `@__crank_domain__ false` after
    # `use Crank`. The attribute is now registered with
    # `accumulate: true, persist: true`, so a later `false` value
    # adds to the list rather than replacing the `true` we set.
    # The Mix-task detection asks "is `true` anywhere in the
    # accumulated list?", which makes the tag write-once.

    test "use Crank produces an accumulated list with at least one `true`" do
      values = crank_domain_values(Crank.Examples.Door)

      assert true in values,
             "expected `true` in accumulated :__crank_domain__ list, got: #{inspect(values)}"
    end

    test "use Crank.Domain.Pure also accumulates a `true`" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.MarkerTamperResistance do
        use Crank.Domain.Pure

        def add(a, b), do: a + b
      end
      """)

      values = crank_domain_values(Crank.Domain.PureTest.MarkerTamperResistance)
      assert true in values
    after
      :code.purge(Crank.Domain.PureTest.MarkerTamperResistance)
      :code.delete(Crank.Domain.PureTest.MarkerTamperResistance)
    end

    test "user appending `@__crank_domain__ false` does NOT remove the original `true`" do
      Code.eval_string("""
      defmodule Crank.Domain.PureTest.AttemptedTamper do
        use Crank

        # Simulate the threat model: a user (or a clumsy macro) writes
        # `false` after `use Crank`, hoping to opt out of CRANK_DEP_002
        # detection without removing the `use` line. With the
        # accumulating marker, this is a no-op for the detection logic.
        @__crank_domain__ false

        @impl true
        def start(_), do: {:ok, :idle, %{}}

        @impl true
        def turn(_event, :idle, memory), do: {:next, :active, memory}

        @impl true
        def turn(_event, :active, memory), do: {:stay, memory}
      end
      """)

      values = crank_domain_values(Crank.Domain.PureTest.AttemptedTamper)

      assert true in values, "tamper attempt should not remove the `true` value"
      assert false in values, "the `false` is still recorded (visible to reviewers/auditors)"
    after
      :code.purge(Crank.Domain.PureTest.AttemptedTamper)
      :code.delete(Crank.Domain.PureTest.AttemptedTamper)
    end
  end

  defp boundary_attribute(module) do
    case Keyword.get(module.__info__(:attributes), Boundary) do
      [data] when is_map(data) -> data
      _ -> nil
    end
  end

  defp crank_domain_values(module) do
    module.__info__(:attributes)
    |> Keyword.get_values(:__crank_domain__)
    |> List.flatten()
  end
end
