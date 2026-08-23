defmodule Crank.Integration.Dep001Test do
  @moduledoc """
  End-to-end test for the topology layer (Phase 1.4 of `purity-enforcement.md`).

  Stages a consumer mix project under `System.tmp_dir!()` that depends on
  `:crank` by path and adds `:crank` to `:compilers`. Asserts that:

    * a domain module (`use Crank`) calling an infrastructure module
      (`use Boundary`) produces `CRANK_DEP_001` in the compile output
    * a domain module calling a `use Crank.Domain.Pure` helper compiles
      cleanly with no `CRANK_DEP_*` diagnostic

  This is the canonical Stage 5 spike validation: the full pipeline runs
  through `Mix.Tasks.Compile.Crank`, Boundary's checker, and
  `Crank.BoundaryIntegration.translate_error/2`. If any seam breaks the
  test fails.
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 120_000

  test "domain module aliasing infrastructure emits CRANK_DEP_001 and clean helper compiles silent" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_project!(crank_root)

    on_exit(fn -> archive_dir(project_dir) end)

    {get_output, get_exit} =
      System.cmd("mix", ["deps.get"],
        cd: project_dir,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert get_exit == 0, "mix deps.get failed: #{get_output}"

    {compile_output, exit_code} =
      System.cmd("mix", ["compile", "--force"],
        cd: project_dir,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    # Violating domain → infra reference produces CRANK_DEP_001
    assert compile_output =~ "[CRANK_DEP_001]",
           "expected CRANK_DEP_001 in compile output, got:\n#{compile_output}"

    # Codex review #27 (2026-05-08): CRANK_DEP_001 is cataloged at
    # `:error` severity, so `mix compile` MUST exit non-zero even
    # without `--warnings-as-errors`. Pre-fix the compile returned
    # `:ok` despite emitting the diagnostic, which let topology
    # violations slip past CI lanes that did not force warnings.
    refute exit_code == 0,
           "expected non-zero exit when CRANK_DEP_001 is emitted; got exit_code=#{exit_code}"

    assert compile_output =~ "ViolatingDomain",
           "expected ViolatingDomain to be named in the diagnostic, got:\n#{compile_output}"

    assert compile_output =~ "Infra",
           "expected Infra boundary to be named, got:\n#{compile_output}"

    # The clean fixture (CleanDomain calls CleanHelper which is a Crank.Domain.Pure)
    # should NOT trigger any CRANK_DEP_* diagnostic
    refute compile_output =~ "CleanDomain references",
           "did not expect CleanDomain to fire CRANK_DEP_*, got:\n#{compile_output}"
  end

  test "nested Domain.Pure dependency failures explain the ancestor requirement" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_nested_domain_project!(crank_root, parent_grant: :none)

    on_exit(fn -> archive_dir(project_dir) end)

    assert_deps_get!(project_dir)

    {compile_output, exit_code} = compile_project(project_dir)

    refute exit_code == 0,
           "expected the forbidden nested dependency to fail compilation, got:\n#{compile_output}"

    assert compile_output =~ "Crank can't be listed as a dependency",
           "expected the rejected dependency to be named, got:\n#{compile_output}"

    assert compile_output =~ "Why:",
           "expected an explanation of Boundary's ancestor rule, got:\n#{compile_output}"

    assert compile_output =~ "Fix:",
           "expected an actionable parent-boundary fix, got:\n#{compile_output}"

    refute compile_output =~ "%{line:",
           "Boundary's internal error map must never be the user-facing message:\n#{compile_output}"
  end

  test "nested Domain.Pure compiles when its parent grants {Crank, :compile}" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_nested_domain_project!(crank_root, parent_grant: :compile)

    on_exit(fn -> archive_dir(project_dir) end)

    assert_deps_get!(project_dir)

    {compile_output, exit_code} = compile_project(project_dir)

    # The whole point of the compile-only default: the minimal ancestor grant
    # — compile-time Crank, nothing more — is enough to host a pure helper.
    assert exit_code == 0,
           "expected the compile-time ancestor grant to compile cleanly, got:\n#{compile_output}"

    refute compile_output =~ "can't be listed as a dependency"
  end

  test "a runtime-only ancestor grant does NOT cover the helper's compile-time dep" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_nested_domain_project!(crank_root, parent_grant: :runtime)

    on_exit(fn -> archive_dir(project_dir) end)

    assert_deps_get!(project_dir)

    {compile_output, exit_code} = compile_project(project_dir)

    # Boundary matches ancestor deps by exact `{name, mode}` tuple, so a parent
    # that grants runtime `Crank` does not cover a nested `{Crank, :compile}`.
    # That is surprising enough that the diagnostic has to say it outright.
    refute exit_code == 0,
           "expected the mode mismatch to fail compilation, got:\n#{compile_output}"

    assert compile_output =~ "Crank can't be listed as a dependency",
           "expected the rejected dependency to be named, got:\n#{compile_output}"

    assert compile_output =~ "matching the mode exactly",
           "expected the fix to name the mode requirement, got:\n#{compile_output}"

    assert compile_output =~ "{Crank, :compile}",
           "expected the required ancestor spelling to be shown, got:\n#{compile_output}"
  end

  test "an ancestor granting both modes covers helpers and FSMs together" do
    crank_root = Path.expand(Path.join(__DIR__, "../.."))
    project_dir = stage_nested_domain_project!(crank_root, parent_grant: :both)

    on_exit(fn -> archive_dir(project_dir) end)

    assert_deps_get!(project_dir)

    {compile_output, exit_code} = compile_project(project_dir)

    assert exit_code == 0,
           "expected the both-modes ancestor grant to compile cleanly, got:\n#{compile_output}"

    refute compile_output =~ "can't be listed as a dependency"
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp stage_project!(crank_root) do
    dir = Path.join(System.tmp_dir!(), "crank_dep_001_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule TestApp.MixProject do
      use Mix.Project

      def project do
        [
          app: :test_app_dep_001,
          version: "0.1.0",
          elixir: "~> 1.15",
          compilers: [:crank] ++ Mix.compilers(),
          deps: [{:crank, path: #{inspect(crank_root)}}]
        ]
      end

      def application do
        [extra_applications: [:logger]]
      end
    end
    """)

    File.write!(Path.join([dir, "lib", "infra.ex"]), """
    defmodule TestApp.Infra do
      use Boundary, deps: [], exports: [Repo]
    end

    defmodule TestApp.Infra.Repo do
      def insert!(record), do: record
    end
    """)

    File.write!(Path.join([dir, "lib", "violating_domain.ex"]), """
    defmodule ViolatingDomain do
      use Crank
      alias TestApp.Infra.Repo

      @impl true
      def start(_), do: {:ok, :idle, %{last: nil}}

      @impl true
      def turn(:save, :idle, memory) do
        # crank-allow: CRANK_PURITY_001
        # reason: e2e topology test fixture for CRANK_DEP_001
        saved = Repo.insert!(:something)
        {:next, :saved, %{memory | last: saved}}
      end
    end
    """)

    File.write!(Path.join([dir, "lib", "clean_helper.ex"]), """
    defmodule CleanHelper do
      use Crank.Domain.Pure

      def add(a, b), do: a + b
    end
    """)

    File.write!(Path.join([dir, "lib", "clean_domain.ex"]), """
    defmodule CleanDomain do
      use Crank, boundary_deps: [CleanHelper]

      @impl true
      def start(_), do: {:ok, :idle, %{value: 0}}

      @impl true
      def turn({:add, x, y}, :idle, memory) do
        {:stay, %{memory | value: CleanHelper.add(x, y)}}
      end
    end
    """)

    dir
  end

  defp stage_nested_domain_project!(crank_root, opts) do
    parent_grant = Keyword.fetch!(opts, :parent_grant)

    dir =
      Path.join(
        System.tmp_dir!(),
        "crank_nested_domain_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule NestedDomain.MixProject do
      use Mix.Project

      def project do
        [
          app: :nested_domain,
          version: "0.1.0",
          elixir: "~> 1.15",
          compilers: [:crank] ++ Mix.compilers(),
          deps: [{:crank, path: #{inspect(crank_root)}}]
        ]
      end

      def application, do: [extra_applications: [:logger]]
    end
    """)

    parent_deps =
      case parent_grant do
        :none -> "[NestedDomain.Value]"
        :runtime -> "[NestedDomain.Value, Crank]"
        :compile -> "[NestedDomain.Value, {Crank, :compile}]"
        :both -> "[NestedDomain.Value, Crank, {Crank, :compile}]"
      end

    File.write!(Path.join(dir, "lib/nested_domain.ex"), """
    defmodule NestedDomain.Value do
      use Boundary, exports: [Data]
    end

    defmodule NestedDomain.Value.Data do
      defstruct [:value]
    end

    defmodule NestedDomain.ToolEvent.Draft do
      use Crank.Domain.Pure, boundary_deps: [NestedDomain.Value]

      def valid?(%NestedDomain.Value.Data{}), do: true
      def valid?(_), do: false
    end

    defmodule NestedDomain.ToolEvent do
      use Boundary, deps: #{parent_deps}, exports: [Draft]
    end
    """)

    dir
  end

  defp assert_deps_get!(project_dir) do
    {output, exit_code} =
      System.cmd("mix", ["deps.get"],
        cd: project_dir,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert exit_code == 0, "mix deps.get failed: #{output}"
  end

  defp compile_project(project_dir) do
    System.cmd("mix", ["compile", "--force", "--warnings-as-errors"],
      cd: project_dir,
      env: [{"MIX_ENV", "test"}],
      stderr_to_stdout: true
    )
  end

  defp archive_dir(dir) do
    archive_root = Path.join(System.tmp_dir!(), "crank_integration_archive")
    File.mkdir_p!(archive_root)
    target = Path.join(archive_root, Path.basename(dir))
    _ = File.rename(dir, target)
    :ok
  end
end
