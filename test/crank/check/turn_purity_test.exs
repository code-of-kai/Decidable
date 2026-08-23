defmodule Crank.Check.TurnPurityTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Controls for the Credo half of purity enforcement.

  The compile-time hook (`Crank.Check.CompileTime`) and this check must walk
  the same bodies. Every positive control below is paired with a negative
  control that isolates the reason the check fired: the same impure call in
  a module Crank does not claim, or in a function Crank does not claim, must
  produce no issue at all.
  """

  alias Crank.Check.TurnPurity

  # Credo is a `runtime: false` dependency, so its AST cache services are not
  # started for us. `Credo.SourceFile.parse/2` calls into them.
  setup_all do
    {:ok, _} = Application.ensure_all_started(:credo)
    :ok
  end

  defp issues(source) do
    source
    |> Credo.SourceFile.parse("lib/example.ex")
    |> TurnPurity.run([])
  end

  defp codes(issues), do: Enum.map(issues, fn issue -> issue.message end)

  describe "use Crank — turn/3 scope" do
    test "flags an impure call inside turn/3" do
      issues =
        issues("""
        defmodule Example.Machine do
          use Crank

          def start(_), do: {:ok, :idle, %{}}

          def turn(_event, :idle, memory) do
            {:next, :active, Map.put(memory, :at, DateTime.utc_now())}
          end
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_004"
      assert issue.line_no == 7
    end

    test "NEGATIVE CONTROL: the same call in a non-turn function is not flagged" do
      issues =
        issues("""
        defmodule Example.Machine do
          use Crank

          def start(_), do: {:ok, :idle, %{}}

          def turn(_event, :idle, memory), do: {:next, :active, memory}

          # The shell of an FSM module is not domain code; only turn/3 is.
          def stamp, do: DateTime.utc_now()
        end
        """)

      assert issues == []
    end
  end

  describe "use Crank.Domain.Pure — whole-module scope" do
    test "flags an impure call inside a public helper" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def timestamp, do: DateTime.utc_now()
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_004"
      assert issue.line_no == 4
    end

    test "flags an impure call inside a private helper" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def compute(x), do: with_log(x)

          defp with_log(x) do
            _ = Logger.info("computing")
            x
          end
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_003"
      assert issue.line_no == 7
    end

    test "flags an impure call inside a multi-clause helper with a guard" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def at(x) when is_integer(x), do: x
          def at(_x), do: :rand.uniform()
        end
        """)

      assert [issue] = issues
      assert issue.line_no == 5
    end

    test "NEGATIVE CONTROL: a pure helper module produces no issues" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def with_tax(amount, rate), do: amount * (1 + rate)

          defp factor(places), do: :math.pow(10, places)

          def round_to(amount, places) do
            f = factor(places)
            Float.round(amount * f) / f
          end
        end
        """)

      assert issues == []
    end
  end

  describe "constructs that used to escape the walk" do
    test "an impure call hidden in a local macro is flagged" do
      issues =
        issues(~S"""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          defmacrop now, do: quote(do: DateTime.utc_now())

          def stamp, do: now()
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_004"
      assert issue.line_no == 4
    end

    test "an impure DEFAULT ARGUMENT is flagged" do
      issues =
        issues(~S"""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def expire(item, now \\ DateTime.utc_now()), do: {item, now}
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_004"
      assert issue.line_no == 4
    end

    test "an impure default argument on a guarded clause is flagged" do
      issues =
        issues(~S"""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def at(x, seed \\ :rand.uniform()) when is_integer(x), do: {x, seed}
        end
        """)

      assert [issue] = issues
      assert issue.line_no == 4
    end

    test "NEGATIVE CONTROL: a macro generating pure code is not flagged" do
      issues =
        issues(~S"""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          defmacrop double(x), do: quote(do: unquote(x) * 2)

          def quadruple(x), do: double(double(x))
        end
        """)

      assert issues == []
    end

    test "NEGATIVE CONTROL: a pure default argument is not flagged" do
      issues =
        issues(~S"""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def with_tax(amount, rate \\ 0.2), do: amount * (1 + rate)
        end
        """)

      assert issues == []
    end

    test "NEGATIVE CONTROL: a macro in a module Crank does not claim is not flagged" do
      issues =
        issues(~S"""
        defmodule Example.PlainModule do
          defmacrop now, do: quote(do: DateTime.utc_now())

          def stamp, do: now()
        end
        """)

      assert issues == []
    end
  end

  describe "modules Crank does not claim" do
    test "NEGATIVE CONTROL: an impure plain module is not Crank's business" do
      issues =
        issues("""
        defmodule Example.PlainModule do
          def timestamp, do: DateTime.utc_now()

          defp log(x) do
            _ = Logger.info("x")
            x
          end
        end
        """)

      assert issues == []
    end

    test "NEGATIVE CONTROL: `use` of an unrelated module with a Crank-shaped name" do
      issues =
        issues("""
        defmodule Example.NotCrank do
          use Crank.Domain.Impure

          def timestamp, do: DateTime.utc_now()
        end
        """)

      assert issues == []
    end
  end

  describe "suppression" do
    test "a matching `# crank-allow:` comment silences the issue" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def timestamp do
            # crank-allow: CRANK_PURITY_004
            # reason: dev-only debug timestamp; never reached in production
            DateTime.utc_now()
          end
        end
        """)

      assert issues == [],
             "expected suppression to silence the issue, got: #{inspect(codes(issues))}"
    end

    test "NEGATIVE CONTROL: a suppression for a different code does not silence it" do
      issues =
        issues("""
        defmodule Example.Helper do
          use Crank.Domain.Pure

          def timestamp do
            # crank-allow: CRANK_PURITY_001
            # reason: wrong code on purpose
            DateTime.utc_now()
          end
        end
        """)

      assert [issue] = issues
      assert issue.message =~ "CRANK_PURITY_004"
    end
  end
end
