defmodule Crank.MixProject do
  use Mix.Project

  @version "2.0.0"
  @source_url "https://github.com/code-of-kai/crank"

  def project do
    [
      app: :crank,
      version: @version,
      # CI tests 1.17 and 1.18 only. The OTP-27 floor is gone with the tracer,
      # so this can widen — but not before something actually builds on 1.15/1.16.
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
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
      ignore_warnings: ".dialyzer_ignore.exs",
      list_unused_filters: true
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Crank.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  # `dev/` holds the Tidewave reload wrapper only. Never packaged: the
  # `files:` list in package/0 ships `lib` and friends, not `dev`.
  defp elixirc_paths(:dev), do: ["lib", "dev"]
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
      "{:ok, pid} = Bandit.start_link(plug: CrankDev.Tidewave, port: #{port}, ip: {127, 0, 0, 1}); ref = Process.monitor(pid); receive do {:DOWN, ^ref, :process, ^pid, reason} -> exit(reason) end"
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
        "CHANGELOG.md",
        "DESIGN.md",
        "ROADMAP.md"
      ],
      groups_for_extras: [
        Violations: ~r/guides\/violations\/.*/,
        Guides: ~r/guides\/.*/
      ],
      # Private, hidden, or historically removed names kept as code spans.
      # Exact list so a new typo still fails `mix docs --warnings-as-errors`.
      skip_code_autolink_to: [
        "Crank.Server.Adapter",
        "Mix.Tasks.Compile.Crank.run/1",
        "Crank.Recovery",
        "Crank.Mix",
        "Crank.PurityTrace.Coordinator",
        "Crank.PurityTrace.Session.trace_sequence/4",
        "Crank.Server.Durable.Child.start_link/5",
        "Crank.Server.Durable.Transaction",
        "Crank.Server.Durable.Runtime",
        "Crank.Server.call/3",
        "Crank.Server.start_from_snapshot/2",
        "Crank.can_crank?/2",
        "Crank.from_snapshot/1",
        "Crank.resume/3",
        "Crank.crank/2",
        "Crank.crank!/2"
      ]
    ]
  end
end
