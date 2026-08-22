defmodule Crank.Integration.PurityTraceBoundaryEdgeTest do
  @moduledoc """
  Real Boundary illegal-edge: a consumer may call exported `Crank.PurityTrace`
  but must not call private `Session`, `Guardian`, or `Coordinator`.
  Not a security sandbox — compile-time xref only.
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  @scratch "/data/tmp/grok-goal-1baf4375e185/implementer/boundary-consumer"

  test "consumer Boundary rejects Session/Guardian/Coordinator and allows PurityTrace" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_consumer!(crank_root)

    {get_output, get_exit} =
      System.cmd("mix", ["deps.get"],
        cd: project_dir,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert get_exit == 0, "mix deps.get failed: #{get_output}"

    {compile_output, compile_exit} =
      System.cmd("mix", ["compile", "--force", "--warnings-as-errors"],
        cd: project_dir,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    File.write!(
      Path.join("/data/tmp/grok-goal-1baf4375e185/implementer", "boundary-illegal-edge.log"),
      compile_output
    )

    refute compile_exit == 0,
           "expected non-zero exit for illegal private edge, got 0:\n#{compile_output}"

    assert compile_output =~ "PtBoundary.SessionLeak" or compile_output =~ "Session",
           "expected Session illegal edge, got:\n#{compile_output}"

    assert compile_output =~ "Guardian" or compile_output =~ "Coordinator" or
             compile_output =~ "forbidden",
           "expected Guardian/Coordinator or forbidden diagnostic, got:\n#{compile_output}"

    refute compile_output =~ "PtBoundary.Clean",
           "clean PurityTrace export should not be named as a violator:\n#{compile_output}"
  end

  defp stage_consumer!(crank_root) do
    dir = Path.join(@scratch, "c#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule PtBoundary.MixProject do
      use Mix.Project

      def project do
        [
          app: :pt_boundary_consumer,
          version: "0.1.0",
          elixir: "~> 1.15",
          compilers: [:boundary] ++ Mix.compilers(),
          deps: [
            {:crank, path: #{inspect(crank_root)}},
            {:boundary, "~> 0.10", runtime: false}
          ]
        ]
      end

      def application do
        [extra_applications: [:logger]]
      end
    end
    """)

    File.write!(Path.join(dir, "lib/clean.ex"), """
    defmodule PtBoundary.Clean do
      use Boundary, deps: [Crank]

      def go do
        Crank.PurityTrace.trace_pure(fn -> :ok end)
      end
    end
    """)

    File.write!(Path.join(dir, "lib/session_leak.ex"), """
    defmodule PtBoundary.SessionLeak do
      use Boundary, deps: [Crank]

      def go do
        Crank.PurityTrace.Session.trace(fn -> :ok end, [])
      end
    end
    """)

    File.write!(Path.join(dir, "lib/guardian_leak.ex"), """
    defmodule PtBoundary.GuardianLeak do
      use Boundary, deps: [Crank]

      def go(pid) do
        Crank.PurityTrace.Guardian.start(pid, pid)
      end
    end
    """)

    File.write!(Path.join(dir, "lib/coordinator_leak.ex"), """
    defmodule PtBoundary.CoordinatorLeak do
      use Boundary, deps: [Crank]

      def go do
        Crank.PurityTrace.Coordinator.exec(fn -> :ok end)
      end
    end
    """)

    dir
  end
end
