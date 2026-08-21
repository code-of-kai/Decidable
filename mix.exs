defmodule Crank.MixProject do
  use Mix.Project

  @version "2.0.0"
  @source_url "https://github.com/code-of-kai/crank"

  def project do
    [
      app: :crank,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      # `compilers: [:crank | Mix.compilers()]` is deliberately omitted here.
      # Crank's gate operates on modules tagged `use Crank` / `use Crank.Domain.Pure`;
      # this library defines those macros and contains zero modules that use them,
      # so wiring `:crank` would activate plumbing with no surface to fire on.
      # `mix crank.check` therefore fails at CRANK_SETUP_001 against this repo
      # by design. The discipline is exercised via `test/integration/*` against
      # staged consumer projects. See `Mix.Tasks.Crank.Check`'s moduledoc for
      # the full rationale.
      deps: deps(),
      aliases: aliases(),
      name: "Crank",
      description:
        "Moore-style pure finite state machines (FSM) for Elixir — testable data structures first, optional gen_statem process adapter",
      source_url: @source_url,
      package: package(),
      docs: docs(),
      dialyzer: dialyzer()
    ]
  end

  def cli do
    [
      preferred_envs: ["test.prop": :test]
    ]
  end

  defp dialyzer do
    [
      plt_add_apps: [:mix, :ex_unit, :credo],
      flags: [:error_handling, :unknown],
      ignore_warnings: ".dialyzer_ignore.exs"
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Crank.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      "test.prop": ["test --include property"],
      # Fail-fast bind: require TIDEWAVE_PORT in 1..65535, match
      # Bandit.start_link, then monitor the pid until :DOWN. No --no-halt:
      # a MatchError or Mix.raise must exit Mix. Loopback stays 127.0.0.1.
      tidewave: &tidewave/1
    ]
  end

  defp tidewave(_args) do
    port = tidewave_port!()

    Mix.Task.run("run", [
      "-e",
      "{:ok, pid} = Bandit.start_link(plug: Tidewave, port: #{port}, ip: {127, 0, 0, 1}); ref = Process.monitor(pid); receive do {:DOWN, ^ref, :process, ^pid, reason} -> exit(reason) end"
    ])
  end

  defp tidewave_port! do
    raw = System.get_env("TIDEWAVE_PORT", "4001")

    case Integer.parse(raw) do
      {port, ""} when port in 1..65_535 ->
        port

      _ ->
        Mix.raise("TIDEWAVE_PORT must be an integer 1..65535, got: #{inspect(raw)}")
    end
  end

  defp deps do
    [
      {:telemetry, "~> 1.0"},
      {:boundary, "~> 0.10"},
      {:stream_data, "~> 1.1", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      # Dev-only MCP runtime introspection (`mix tidewave`, TIDEWAVE_PORT
      # default 4001, 127.0.0.1). `only: :dev` keeps both out of the
      # published Hex requirements.
      {:tidewave, "~> 0.9", only: :dev},
      {:bandit, "~> 1.12", only: :dev}
    ]
  end

  defp package do
    [
      name: "crank",
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      },
      files:
        ~w(lib priv guides assets .formatter.exs mix.exs README.md LICENSE CHANGELOG.md DESIGN.md ROADMAP.md)
    ]
  end

  defp docs do
    [
      main: "Crank",
      logo: "assets/logo.jpg",
      source_ref: "v#{@version}",
      extras: [
        "guides/composing-work.md",
        "guides/hexagonal-architecture.md",
        "guides/transitions-and-guards.md",
        "guides/recovery.md",
        "guides/moore.md",
        "guides/hierarchy.md",
        "guides/typing-state-and-memory.md",
        "guides/property-testing.md",
        "guides/boundary-setup.md",
        "guides/suppressions.md",
        "guides/violations/index.md",
        "guides/violations/CRANK_PURITY_001.md",
        "guides/violations/CRANK_PURITY_002.md",
        "guides/violations/CRANK_PURITY_003.md",
        "guides/violations/CRANK_PURITY_004.md",
        "guides/violations/CRANK_PURITY_005.md",
        "guides/violations/CRANK_PURITY_006.md",
        "guides/violations/CRANK_PURITY_007.md",
        "guides/violations/CRANK_DEP_001.md",
        "guides/violations/CRANK_DEP_002.md",
        "guides/violations/CRANK_DEP_003.md",
        "guides/violations/CRANK_TYPE_001.md",
        "guides/violations/CRANK_TYPE_002.md",
        "guides/violations/CRANK_TYPE_003.md",
        "guides/violations/CRANK_RUNTIME_001.md",
        "guides/violations/CRANK_RUNTIME_002.md",
        "guides/violations/CRANK_TRACE_001.md",
        "guides/violations/CRANK_TRACE_002.md",
        "guides/violations/CRANK_META_001.md",
        "guides/violations/CRANK_META_002.md",
        "guides/violations/CRANK_META_003.md",
        "guides/violations/CRANK_META_004.md",
        "guides/violations/CRANK_SETUP_001.md",
        "guides/violations/CRANK_SETUP_002.md",
        "CHANGELOG.md",
        "DESIGN.md",
        "ROADMAP.md"
      ],
      groups_for_extras: [
        Violations: ~r/guides\/violations\/.*/,
        Guides: ~r/guides\/.*/
      ]
    ]
  end
end
