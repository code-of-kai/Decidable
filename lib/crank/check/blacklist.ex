defmodule Crank.Check.Blacklist do
  @moduledoc """
  Single source of truth for the call-site impurity blacklist.

  Used by:

    * `Crank.Check.TurnPurity` (the Credo check, Phase 1.1)
    * `Crank.Check.CompileTime` (the `@before_compile` hook, Phase 1.3)
    * `Crank.PurityTrace` (the runtime tracer, Phase 2.1)

  Each entry is a `{matcher, code, message}` tuple where `matcher` is one of:

    * `{:module, "Repo"}` — any call whose receiver alias is exactly `Repo`
      (e.g., `MyApp.Repo`, but not `Repository`)
    * `{:prefix, "Ecto"}` — any call whose receiver alias starts with `Ecto.`
      (e.g., `Ecto.Query`, `Ecto.Multi`)
    * `{:erlang, :rand}` — any call to a function in the `:rand` Erlang module
    * `{:mfa, {DateTime, :utc_now, 0}}` — exact match on module/function/arity
    * `{:mfa_any_arity, {String, :to_atom}}` — match by module/function regardless of arity
    * `{:special_form, :send}` — Elixir special form / kernel function (`send/2`)

  The list is intentionally explicit. Adding entries is non-breaking;
  removing entries requires a major version bump.
  """

  alias Crank.Errors.Catalog

  @typedoc "A single blacklist entry."
  @type entry :: %{
          required(:matcher) => matcher(),
          required(:code) => binary(),
          required(:message) => binary()
        }

  @typedoc "How a blacklist entry matches an AST call."
  @type matcher ::
          {:module, binary()}
          | {:prefix, binary()}
          | {:erlang, atom()}
          | {:mfa, {module(), atom(), non_neg_integer()}}
          | {:mfa_any_arity, {module(), atom()}}
          | {:special_form, atom()}

  @entries [
    # ── Database / external services (CRANK_PURITY_001) ─────────────────────
    %{
      matcher: {:module, "Repo"},
      code: "CRANK_PURITY_001",
      message: "Repo.* call inside turn/3 — use telemetry-as-want for persistence"
    },
    %{
      matcher: {:prefix, "Ecto"},
      code: "CRANK_PURITY_001",
      message: "Ecto.* call inside turn/3 — domain logic must not touch persistence"
    },
    %{
      matcher: {:module, "HTTPoison"},
      code: "CRANK_PURITY_001",
      message: "HTTPoison call inside turn/3 — sample HTTP responses at the boundary"
    },
    %{
      matcher: {:module, "Tesla"},
      code: "CRANK_PURITY_001",
      message: "Tesla call inside turn/3 — sample HTTP responses at the boundary"
    },
    %{
      matcher: {:module, "Finch"},
      code: "CRANK_PURITY_001",
      message: "Finch call inside turn/3 — sample HTTP responses at the boundary"
    },
    %{
      matcher: {:module, "Req"},
      code: "CRANK_PURITY_001",
      message: "Req call inside turn/3 — sample HTTP responses at the boundary"
    },
    %{
      matcher: {:prefix, "Swoosh"},
      code: "CRANK_PURITY_001",
      message: "Swoosh.* call inside turn/3 — declare email via wants/2 or telemetry"
    },
    %{
      matcher: {:prefix, "Bamboo"},
      code: "CRANK_PURITY_001",
      message: "Bamboo.* call inside turn/3 — declare email via wants/2 or telemetry"
    },
    %{
      matcher: {:module, "Mailer"},
      code: "CRANK_PURITY_001",
      message: "Mailer call inside turn/3 — declare email via wants/2 or telemetry"
    },
    %{
      matcher: {:module, "Oban"},
      code: "CRANK_PURITY_001",
      message: "Oban call inside turn/3 — declare jobs via wants/2 or telemetry"
    },

    # ── Logging (CRANK_PURITY_003) ──────────────────────────────────────────
    %{
      matcher: {:prefix, "Logger"},
      code: "CRANK_PURITY_003",
      message:
        "Logger.* call inside turn/3 — use telemetry-as-want; attach a logging adapter at the boundary"
    },

    # ── Stdlib non-determinism: time (CRANK_PURITY_004) ─────────────────────
    %{
      matcher: {:mfa, {DateTime, :utc_now, 0}},
      code: "CRANK_PURITY_004",
      message: "DateTime.utc_now/0 inside turn/3 — pass timestamps in via the event"
    },
    %{
      matcher: {:mfa, {DateTime, :utc_now, 1}},
      code: "CRANK_PURITY_004",
      message: "DateTime.utc_now/1 inside turn/3 — pass timestamps in via the event"
    },
    %{
      matcher: {:mfa, {Date, :utc_today, 0}},
      code: "CRANK_PURITY_004",
      message: "Date.utc_today/0 inside turn/3 — pass dates in via the event"
    },
    %{
      matcher: {:mfa, {Time, :utc_now, 0}},
      code: "CRANK_PURITY_004",
      message: "Time.utc_now/0 inside turn/3 — pass times in via the event"
    },
    %{
      matcher: {:mfa, {NaiveDateTime, :utc_now, 0}},
      code: "CRANK_PURITY_004",
      message: "NaiveDateTime.utc_now/0 inside turn/3 — pass timestamps in via the event"
    },

    # ── Stdlib non-determinism: randomness ──────────────────────────────────
    %{
      matcher: {:erlang, :rand},
      code: "CRANK_PURITY_004",
      message: ":rand.* inside turn/3 — pass random values in via the event"
    },
    %{
      matcher: {:erlang, :random},
      code: "CRANK_PURITY_004",
      message: ":random.* inside turn/3 — pass random values in via the event"
    },
    %{
      matcher: {:mfa, {:crypto, :strong_rand_bytes, 1}},
      code: "CRANK_PURITY_004",
      message: ":crypto.strong_rand_bytes/1 inside turn/3 — pass random bytes in via the event"
    },

    # ── Stdlib non-determinism: system time / unique integers ───────────────
    %{
      matcher: {:mfa_any_arity, {System, :os_time}},
      code: "CRANK_PURITY_004",
      message: "System.os_time inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {System, :system_time}},
      code: "CRANK_PURITY_004",
      message: "System.system_time inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {System, :monotonic_time}},
      code: "CRANK_PURITY_004",
      message: "System.monotonic_time inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {System, :time_offset}},
      code: "CRANK_PURITY_004",
      message: "System.time_offset inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {System, :unique_integer}},
      code: "CRANK_PURITY_004",
      message: "System.unique_integer inside turn/3 — pass identifiers in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :system_time}},
      code: "CRANK_PURITY_004",
      message: ":erlang.system_time inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :monotonic_time}},
      code: "CRANK_PURITY_004",
      message: ":erlang.monotonic_time inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :time_offset}},
      code: "CRANK_PURITY_004",
      message: ":erlang.time_offset inside turn/3 — pass time in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :unique_integer}},
      code: "CRANK_PURITY_004",
      message: ":erlang.unique_integer inside turn/3 — pass identifiers in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :tc}},
      code: "CRANK_PURITY_004",
      message: ":timer.tc inside turn/3 — measure elapsed time at the boundary"
    },

    # ── Process / ambient state (CRANK_PURITY_006) ──────────────────────────
    %{
      matcher: {:mfa_any_arity, {Process, :put}},
      code: "CRANK_PURITY_006",
      message: "Process.put inside turn/3 — carry state through memory, never via process dict"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :get}},
      code: "CRANK_PURITY_006",
      message: "Process.get inside turn/3 — carry state through memory"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :delete}},
      code: "CRANK_PURITY_006",
      message: "Process.delete inside turn/3 — carry state through memory"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :get_keys}},
      code: "CRANK_PURITY_006",
      message: "Process.get_keys inside turn/3 — process dictionary contents are ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :put}},
      code: "CRANK_PURITY_006",
      message: ":erlang.put inside turn/3 — carry state through memory, never via process dict"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :get}},
      code: "CRANK_PURITY_006",
      message: ":erlang.get inside turn/3 — process dictionary contents are ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :get_keys}},
      code: "CRANK_PURITY_006",
      message: ":erlang.get_keys inside turn/3 — process dictionary contents are ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :erase}},
      code: "CRANK_PURITY_006",
      message: ":erlang.erase inside turn/3 — carry state through memory, never via process dict"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :info}},
      code: "CRANK_PURITY_006",
      message: "Process.info inside turn/3 — process runtime state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :process_info}},
      code: "CRANK_PURITY_006",
      message: ":erlang.process_info inside turn/3 — process runtime state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :group_leader}},
      code: "CRANK_PURITY_006",
      message: "Process.group_leader inside turn/3 — process topology is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :group_leader}},
      code: "CRANK_PURITY_006",
      message: ":erlang.group_leader inside turn/3 — process topology is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :alive?}},
      code: "CRANK_PURITY_006",
      message: "Process.alive? inside turn/3 — process liveness is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :list}},
      code: "CRANK_PURITY_006",
      message: "Process.list inside turn/3 — the VM process set is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :registered}},
      code: "CRANK_PURITY_006",
      message: "Process.registered inside turn/3 — the process registry is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :whereis}},
      code: "CRANK_PURITY_006",
      message: "Process.whereis inside turn/3 — process registration is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :register}},
      code: "CRANK_PURITY_006",
      message: "Process.register inside turn/3 — process registration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :unregister}},
      code: "CRANK_PURITY_006",
      message: "Process.unregister inside turn/3 — process registration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :flag}},
      code: "CRANK_PURITY_006",
      message: "Process.flag inside turn/3 — process runtime configuration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :set_label}},
      code: "CRANK_PURITY_006",
      message: "Process.set_label inside turn/3 — process runtime metadata is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :is_process_alive}},
      code: "CRANK_PURITY_006",
      message: ":erlang.is_process_alive inside turn/3 — process liveness is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :processes}},
      code: "CRANK_PURITY_006",
      message: ":erlang.processes inside turn/3 — the VM process set is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :registered}},
      code: "CRANK_PURITY_006",
      message: ":erlang.registered inside turn/3 — the process registry is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :whereis}},
      code: "CRANK_PURITY_006",
      message: ":erlang.whereis inside turn/3 — process registration is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :register}},
      code: "CRANK_PURITY_006",
      message: ":erlang.register inside turn/3 — process registration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :unregister}},
      code: "CRANK_PURITY_006",
      message: ":erlang.unregister inside turn/3 — process registration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :process_flag}},
      code: "CRANK_PURITY_006",
      message: ":erlang.process_flag inside turn/3 — process configuration is ambient state"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :system_info}},
      code: "CRANK_PURITY_006",
      message: ":erlang.system_info inside turn/3 — VM runtime state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :memory}},
      code: "CRANK_PURITY_006",
      message: ":erlang.memory inside turn/3 — VM memory state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :statistics}},
      code: "CRANK_PURITY_006",
      message: ":erlang.statistics inside turn/3 — VM scheduler state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Node, :alive?}},
      code: "CRANK_PURITY_006",
      message: "Node.alive? inside turn/3 — distribution state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Node, :list}},
      code: "CRANK_PURITY_006",
      message: "Node.list inside turn/3 — connected nodes are ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Node, :get_cookie}},
      code: "CRANK_PURITY_006",
      message: "Node.get_cookie inside turn/3 — distribution configuration is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {Node, :set_cookie}},
      code: "CRANK_PURITY_006",
      message:
        "Node.set_cookie inside turn/3 — distribution configuration belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :is_alive}},
      code: "CRANK_PURITY_006",
      message: ":erlang.is_alive inside turn/3 — distribution state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :nodes}},
      code: "CRANK_PURITY_006",
      message: ":erlang.nodes inside turn/3 — connected nodes are ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :get_cookie}},
      code: "CRANK_PURITY_006",
      message: ":erlang.get_cookie inside turn/3 — distribution configuration is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :set_cookie}},
      code: "CRANK_PURITY_006",
      message:
        ":erlang.set_cookie inside turn/3 — distribution configuration belongs at the boundary"
    },
    %{
      matcher: {:erlang, :ets},
      code: "CRANK_PURITY_006",
      message: ":ets.* inside turn/3 — load needed values into memory at start"
    },
    %{
      matcher: {:erlang, :persistent_term},
      code: "CRANK_PURITY_006",
      message: ":persistent_term.* inside turn/3 — load values into memory at start"
    },
    %{
      matcher: {:erlang, :atomics},
      code: "CRANK_PURITY_006",
      message: ":atomics.* inside turn/3 — domain logic should not read shared atomics"
    },
    %{
      matcher: {:erlang, :counters},
      code: "CRANK_PURITY_006",
      message: ":counters.* inside turn/3 — domain logic should not read shared counters"
    },

    # ── Configuration (CRANK_PURITY_006) ────────────────────────────────────
    %{
      matcher: {:mfa_any_arity, {Application, :get_env}},
      code: "CRANK_PURITY_006",
      message: "Application.get_env inside turn/3 — pass config in via start/1"
    },
    %{
      matcher: {:mfa_any_arity, {Application, :fetch_env}},
      code: "CRANK_PURITY_006",
      message: "Application.fetch_env inside turn/3 — pass config in via start/1"
    },
    %{
      matcher: {:mfa_any_arity, {Application, :fetch_env!}},
      code: "CRANK_PURITY_006",
      message: "Application.fetch_env! inside turn/3 — pass config in via start/1"
    },
    %{
      matcher: {:mfa_any_arity, {Application, :put_env}},
      code: "CRANK_PURITY_006",
      message: "Application.put_env inside turn/3 — configure the application at its boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Application, :delete_env}},
      code: "CRANK_PURITY_006",
      message: "Application.delete_env inside turn/3 — configure the application at its boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:application, :set_env}},
      code: "CRANK_PURITY_006",
      message: ":application.set_env inside turn/3 — configure the application at its boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:application, :unset_env}},
      code: "CRANK_PURITY_006",
      message: ":application.unset_env inside turn/3 — configure the application at its boundary"
    },

    # ── Filesystem / OS (CRANK_PURITY_006) ──────────────────────────────────
    %{
      matcher: {:erlang, :os},
      code: "CRANK_PURITY_006",
      message: ":os.* inside turn/3 — sample environment values at the boundary"
    },
    %{
      matcher: {:prefix, "File"},
      code: "CRANK_PURITY_006",
      message: "File.* inside turn/3 — file IO belongs in adapters"
    },
    %{
      matcher: {:erlang, :file},
      code: "CRANK_PURITY_006",
      message: ":file.* inside turn/3 — file IO belongs in adapters"
    },

    # ── Ports and standard IO (CRANK_PURITY_006) ────────────────────────────
    %{
      matcher: {:prefix, "Port"},
      code: "CRANK_PURITY_006",
      message: "Port.* inside turn/3 — external resources belong in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :open_port}},
      code: "CRANK_PURITY_006",
      message: ":erlang.open_port inside turn/3 — external resources belong in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_command}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_command inside turn/3 — port IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_connect}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_connect inside turn/3 — port topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_close}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_close inside turn/3 — port lifecycle belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :ports}},
      code: "CRANK_PURITY_006",
      message: ":erlang.ports inside turn/3 — the VM port set is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_info}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_info inside turn/3 — port runtime state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_call}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_call inside turn/3 — port IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_control}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_control inside turn/3 — port IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_get_data}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_get_data inside turn/3 — port runtime state is ambient input"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :port_set_data}},
      code: "CRANK_PURITY_006",
      message: ":erlang.port_set_data inside turn/3 — port runtime state belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :binread}},
      code: "CRANK_PURITY_006",
      message: "IO.binread inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :binstream}},
      code: "CRANK_PURITY_006",
      message: "IO.binstream inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :binwrite}},
      code: "CRANK_PURITY_006",
      message: "IO.binwrite inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :each_binstream}},
      code: "CRANK_PURITY_006",
      message: "IO.each_binstream inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :each_stream}},
      code: "CRANK_PURITY_006",
      message: "IO.each_stream inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :getn}},
      code: "CRANK_PURITY_006",
      message: "IO.getn inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :gets}},
      code: "CRANK_PURITY_006",
      message: "IO.gets inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :inspect}},
      code: "CRANK_PURITY_006",
      message: "IO.inspect inside turn/3 — observability belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :puts}},
      code: "CRANK_PURITY_006",
      message: "IO.puts inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :read}},
      code: "CRANK_PURITY_006",
      message: "IO.read inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :stream}},
      code: "CRANK_PURITY_006",
      message: "IO.stream inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :warn}},
      code: "CRANK_PURITY_006",
      message: "IO.warn inside turn/3 — observability belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :warn_once}},
      code: "CRANK_PURITY_006",
      message: "IO.warn_once inside turn/3 — observability belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {IO, :write}},
      code: "CRANK_PURITY_006",
      message: "IO.write inside turn/3 — IO belongs in adapters"
    },
    %{
      matcher: {:erlang, :io},
      code: "CRANK_PURITY_006",
      message: ":io.* inside turn/3 — IO belongs in adapters"
    },

    # ── Code evaluation (CRANK_PURITY_006) ──────────────────────────────────
    %{
      matcher: {:mfa_any_arity, {Code, :eval_string}},
      code: "CRANK_PURITY_006",
      message: "Code.eval_string inside turn/3 — runtime code evaluation breaks purity"
    },
    %{
      matcher: {:mfa_any_arity, {Code, :eval_quoted}},
      code: "CRANK_PURITY_006",
      message: "Code.eval_quoted inside turn/3 — runtime code evaluation breaks purity"
    },
    %{
      matcher: {:mfa_any_arity, {Code, :compile_string}},
      code: "CRANK_PURITY_006",
      message: "Code.compile_string inside turn/3 — runtime compilation breaks purity"
    },

    # ── Atom-table mutation (CRANK_TRACE_001 — runtime; flagged statically too) ─
    %{
      matcher: {:mfa_any_arity, {String, :to_atom}},
      code: "CRANK_PURITY_006",
      message:
        "String.to_atom inside turn/3 — mutates the global atom table; use String.to_existing_atom/1"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :list_to_atom}},
      code: "CRANK_PURITY_006",
      message: ":erlang.list_to_atom inside turn/3 — mutates the global atom table"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :binary_to_atom}},
      code: "CRANK_PURITY_006",
      message: ":erlang.binary_to_atom inside turn/3 — mutates the global atom table"
    },

    # ── Identity reads (CRANK_PURITY_004) ───────────────────────────────────
    %{
      matcher: {:mfa, {Kernel, :make_ref, 0}},
      code: "CRANK_PURITY_004",
      message: "make_ref/0 inside turn/3 — pass identifiers in via the event"
    },
    %{
      matcher: {:mfa, {Kernel, :self, 0}},
      code: "CRANK_PURITY_004",
      message: "self/0 inside turn/3 — domain logic should not depend on process identity"
    },
    %{
      matcher: {:mfa, {Kernel, :node, 0}},
      code: "CRANK_PURITY_004",
      message: "node/0 inside turn/3 — domain logic should not depend on node identity"
    },
    %{
      matcher: {:mfa, {Kernel, :node, 1}},
      code: "CRANK_PURITY_004",
      message: "node/1 inside turn/3 — domain logic should not depend on node identity"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :make_ref}},
      code: "CRANK_PURITY_004",
      message: ":erlang.make_ref inside turn/3 — pass identifiers in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :self}},
      code: "CRANK_PURITY_004",
      message: ":erlang.self inside turn/3 — domain logic should not depend on process identity"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :node}},
      code: "CRANK_PURITY_004",
      message: ":erlang.node inside turn/3 — domain logic should not depend on node identity"
    },
    %{
      matcher: {:mfa_any_arity, {Node, :self}},
      code: "CRANK_PURITY_004",
      message: "Node.self inside turn/3 — domain logic should not depend on node identity"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :alias}},
      code: "CRANK_PURITY_004",
      message: "Process.alias inside turn/3 — pass identifiers in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :alias}},
      code: "CRANK_PURITY_004",
      message: ":erlang.alias inside turn/3 — pass identifiers in via the event"
    },

    # ── Process communication (CRANK_PURITY_005) ────────────────────────────
    %{
      matcher: {:special_form, :send},
      code: "CRANK_PURITY_005",
      message: "send/2 inside turn/3 — declare via wants/2 with `{:send, dest, message}`"
    },
    %{
      matcher: {:special_form, :receive},
      code: "CRANK_PURITY_005",
      message: "receive inside turn/3 — pass the message in as the event"
    },
    %{
      matcher: {:special_form, :spawn_monitor},
      code: "CRANK_PURITY_005",
      message: "spawn_monitor inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Kernel, :send}},
      code: "CRANK_PURITY_005",
      message: "Kernel.send inside turn/3 — declare the send as data via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {Kernel, :spawn}},
      code: "CRANK_PURITY_005",
      message: "Kernel.spawn inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Kernel, :spawn_link}},
      code: "CRANK_PURITY_005",
      message: "Kernel.spawn_link inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Kernel, :spawn_monitor}},
      code: "CRANK_PURITY_005",
      message: "Kernel.spawn_monitor inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :send}},
      code: "CRANK_PURITY_005",
      message: "Process.send inside turn/3 — declare the send as data via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :send_after}},
      code: "CRANK_PURITY_005",
      message: "Process.send_after inside turn/3 — declare via wants/2 with `{:after, ms, event}`"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :spawn}},
      code: "CRANK_PURITY_005",
      message: "Process.spawn inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :monitor}},
      code: "CRANK_PURITY_005",
      message: "Process.monitor inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :demonitor}},
      code: "CRANK_PURITY_005",
      message: "Process.demonitor inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :link}},
      code: "CRANK_PURITY_005",
      message: "Process.link inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :unlink}},
      code: "CRANK_PURITY_005",
      message: "Process.unlink inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :exit}},
      code: "CRANK_PURITY_005",
      message: "Process.exit inside turn/3 — process signalling belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :read_timer}},
      code: "CRANK_PURITY_005",
      message: "Process.read_timer inside turn/3 — pass timer state in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :cancel_timer}},
      code: "CRANK_PURITY_005",
      message: "Process.cancel_timer inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :unalias}},
      code: "CRANK_PURITY_005",
      message: "Process.unalias inside turn/3 — process addressing belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :sleep}},
      code: "CRANK_PURITY_005",
      message: "Process.sleep inside turn/3 — model elapsed time as an event"
    },
    %{
      matcher: {:mfa_any_arity, {Process, :hibernate}},
      code: "CRANK_PURITY_005",
      message: "Process.hibernate inside turn/3 — process lifecycle belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :send}},
      code: "CRANK_PURITY_005",
      message: ":erlang.send inside turn/3 — declare the send as data via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :send_after}},
      code: "CRANK_PURITY_005",
      message: ":erlang.send_after inside turn/3 — declare the timer as data via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :start_timer}},
      code: "CRANK_PURITY_005",
      message: ":erlang.start_timer inside turn/3 — declare the timer as data via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :spawn}},
      code: "CRANK_PURITY_005",
      message: ":erlang.spawn inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :spawn_link}},
      code: "CRANK_PURITY_005",
      message: ":erlang.spawn_link inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :spawn_monitor}},
      code: "CRANK_PURITY_005",
      message: ":erlang.spawn_monitor inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :spawn_opt}},
      code: "CRANK_PURITY_005",
      message: ":erlang.spawn_opt inside turn/3 — process creation belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :monitor}},
      code: "CRANK_PURITY_005",
      message: ":erlang.monitor inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :demonitor}},
      code: "CRANK_PURITY_005",
      message: ":erlang.demonitor inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :link}},
      code: "CRANK_PURITY_005",
      message: ":erlang.link inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :unlink}},
      code: "CRANK_PURITY_005",
      message: ":erlang.unlink inside turn/3 — process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa, {:erlang, :exit, 2}},
      code: "CRANK_PURITY_005",
      message: ":erlang.exit inside turn/3 — process signalling belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :read_timer}},
      code: "CRANK_PURITY_005",
      message: ":erlang.read_timer inside turn/3 — pass timer state in via the event"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :cancel_timer}},
      code: "CRANK_PURITY_005",
      message: ":erlang.cancel_timer inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :unalias}},
      code: "CRANK_PURITY_005",
      message: ":erlang.unalias inside turn/3 — process addressing belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :apply_after}},
      code: "CRANK_PURITY_005",
      message: ":timer.apply_after inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :apply_interval}},
      code: "CRANK_PURITY_005",
      message: ":timer.apply_interval inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :apply_repeatedly}},
      code: "CRANK_PURITY_005",
      message: ":timer.apply_repeatedly inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :cancel}},
      code: "CRANK_PURITY_005",
      message: ":timer.cancel inside turn/3 — timer lifecycle belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :exit_after}},
      code: "CRANK_PURITY_005",
      message: ":timer.exit_after inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :kill_after}},
      code: "CRANK_PURITY_005",
      message: ":timer.kill_after inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :send_after}},
      code: "CRANK_PURITY_005",
      message: ":timer.send_after inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :send_interval}},
      code: "CRANK_PURITY_005",
      message: ":timer.send_interval inside turn/3 — declare timer effects via wants/2"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :sleep}},
      code: "CRANK_PURITY_005",
      message: ":timer.sleep inside turn/3 — model elapsed time as an event"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :start}},
      code: "CRANK_PURITY_005",
      message: ":timer.start inside turn/3 — timer lifecycle belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:timer, :start_link}},
      code: "CRANK_PURITY_005",
      message: ":timer.start_link inside turn/3 — timer lifecycle belongs at the boundary"
    },
    %{
      matcher: {:prefix, "Node"},
      code: "CRANK_PURITY_005",
      message: "Node.* inside turn/3 — distributed process topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :disconnect_node}},
      code: "CRANK_PURITY_005",
      message: ":erlang.disconnect_node inside turn/3 — node topology belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {:erlang, :monitor_node}},
      code: "CRANK_PURITY_005",
      message: ":erlang.monitor_node inside turn/3 — node topology belongs at the boundary"
    },
    %{
      matcher: {:erlang, :net_kernel},
      code: "CRANK_PURITY_005",
      message: ":net_kernel.* inside turn/3 — distribution belongs at the boundary"
    },
    %{
      matcher: {:erlang, :net_adm},
      code: "CRANK_PURITY_005",
      message: ":net_adm.* inside turn/3 — distribution belongs at the boundary"
    },
    %{
      matcher: {:mfa_any_arity, {GenServer, :cast}},
      code: "CRANK_PURITY_005",
      message: "GenServer.cast inside turn/3 — declare via wants/2 with `{:send, dest, message}`"
    },
    %{
      matcher: {:mfa_any_arity, {GenServer, :call}},
      code: "CRANK_PURITY_005",
      message: "GenServer.call inside turn/3 — synchronous IO breaks purity; use saga pattern"
    },
    %{
      matcher: {:mfa_any_arity, {Task, :start}},
      code: "CRANK_PURITY_005",
      message: "Task.start inside turn/3 — declare effect via wants/2 or telemetry adapter"
    },
    %{
      matcher: {:mfa_any_arity, {Task, :async}},
      code: "CRANK_PURITY_005",
      message: "Task.async inside turn/3 — declare effect via wants/2 or telemetry adapter"
    },
    %{
      matcher: {:special_form, :spawn},
      code: "CRANK_PURITY_005",
      message: "spawn inside turn/3 — declare effect via wants/2 or telemetry adapter"
    },
    %{
      matcher: {:special_form, :spawn_link},
      code: "CRANK_PURITY_005",
      message: "spawn_link inside turn/3 — declare effect via wants/2 or telemetry adapter"
    }
  ]

  @entry_count length(@entries)

  @doc "Returns every blacklist entry."
  @spec all() :: [entry()]
  def all, do: @entries

  @doc "Returns the count of blacklist entries (for catalog/test consistency)."
  @spec count() :: non_neg_integer()
  def count, do: @entry_count

  # Resolve the runtime-traceable modules at compile time so this is a
  # constant-time lookup. Only `:module` and `:prefix` matchers
  # contribute — MFA matchers are already covered by the existing
  # `default_forbidden_targets/0` list, and `:erlang`/`:special_form`
  # matchers either map to atoms already in that list or aren't
  # traceable. Sub-namespaces (e.g. `Ecto.Query`) need to be loaded
  # for their own trace patterns to fire; we commit to the canonical
  # atoms here and let users extend via `:additional_forbidden_modules` for
  # application-specific coverage.
  @runtime_module_targets Enum.map(@entries, fn
                            %{matcher: {:module, name}} -> Module.concat([name])
                            %{matcher: {:prefix, name}} -> Module.concat([name])
                            _ -> nil
                          end)
                          |> Enum.reject(&is_nil/1)
                          |> Enum.uniq()

  @doc """
  Returns the subset of blacklist entries whose matchers can be expressed
  as `:trace.function/4` patterns at runtime.

  The static blacklist matches AST nodes by string-prefix
  (`{:prefix, "Ecto"}`) and string-name (`{:module, "Repo"}`); those
  representations work for compile-time AST analysis but not for the
  BEAM trace API, which requires concrete module atoms. This function
  derives the trace-compatible subset so `Crank.PurityTrace`'s default
  forbidden list stays aligned with the static layer's policy.

  **Caveat:** prefix-matched infra modules with user-aliased names
  (`MyApp.Repo`) are not covered by this default — only the canonical
  module name (`Repo`, `Ecto`, etc.). Boundary catches the topology
  side; users who need runtime tracing of aliased modules add them via
  `:additional_forbidden_modules`. `:forbidden_modules` is an intentional
  full replacement and disables the default cold-prefix tracker.
  """
  @spec runtime_module_targets() :: [module()]
  def runtime_module_targets, do: @runtime_module_targets

  # Prefix matchers, exposed separately so `Crank.PurityTrace` can expand
  # them against `:code.all_loaded()` at trace-session setup. The static
  # blacklist treats `{:prefix, "Ecto"}` as covering `Ecto.Query`,
  # `Ecto.Multi`, etc.; the runtime layer needs the same transitive
  # coverage to avoid false-clean verdicts on submodule calls.
  #
  # Codex review #28 (2026-05-08): prior `runtime_module_targets/0`
  # collapsed prefixes to a single root atom (`Ecto`), so calls into
  # `Ecto.Query.from/2` were not caught by default — only manual
  # explicit target opt-in, which contradicts the documented
  # alignment between static and runtime layers.
  @runtime_prefix_targets Enum.map(@entries, fn
                            %{matcher: {:prefix, name}} -> name
                            _ -> nil
                          end)
                          |> Enum.reject(&is_nil/1)
                          |> Enum.uniq()

  @runtime_elixir_prefixes Enum.map(@runtime_prefix_targets, &"Elixir.#{&1}")

  @doc """
  Returns the prefix strings whose runtime trace coverage requires
  expansion against currently-loaded modules at trace-session setup
  time. See `runtime_module_targets/0` for the canonical-atom subset.
  """
  @spec runtime_prefix_targets() :: [binary()]
  def runtime_prefix_targets, do: @runtime_prefix_targets

  @doc false
  @spec runtime_prefix_module?(module()) :: boolean()
  def runtime_prefix_module?(module) when is_atom(module) do
    module_name = Atom.to_string(module)

    Enum.any?(@runtime_elixir_prefixes, fn prefix ->
      module_name == prefix or String.starts_with?(module_name, prefix <> ".")
    end)
  end

  @doc false
  @spec loaded_runtime_prefix_targets() :: [module()]
  def loaded_runtime_prefix_targets do
    for {module, _path} <- :code.all_loaded(),
        runtime_prefix_module?(module),
        uniq: true,
        do: module
  end

  @doc """
  Checks whether a remote call AST node matches any blacklist entry.

  Returns `{:violation, code, message, fix_url}` or `nil`. The caller decides
  whether to wrap the result in a `Crank.Errors.Violation` (the static checks
  do; the runtime tracer does so in a different way via trace patterns).

  ## Examples

      iex> ast = quote(do: Repo.insert!(record))
      iex> Crank.Check.Blacklist.match_call(ast)
      {:violation, "CRANK_PURITY_001", "Repo.* call inside turn/3 — use telemetry-as-want for persistence", _}
  """
  @spec match_call(Macro.t()) :: {:violation, binary(), binary(), binary()} | nil
  def match_call(ast) do
    Enum.find_value(@entries, fn entry ->
      if matches?(entry.matcher, ast) do
        {:ok, catalog_entry} = Catalog.fetch(entry.code)
        {:violation, entry.code, entry.message, catalog_entry.doc_url}
      end
    end)
  end

  @typedoc """
  Where a blacklisted call was found.

  `:turn` is a `turn/3` clause body. `:domain_pure` is any function body in
  a `use Crank.Domain.Pure` helper; the two-element form additionally names
  the enclosing function (e.g. `"timestamp/0"`), which the compile-time
  check knows and the Credo check does not.
  """
  @type scope :: :turn | :domain_pure | {:domain_pure, function_label :: binary()}

  @doc false
  @spec diagnostic_parts(binary(), binary(), scope()) ::
          {why :: binary(), fix :: binary()}
  def diagnostic_parts(code, message, scope) when is_binary(code) and is_binary(message) do
    scoped_message = scope_message(message, scope)

    case String.split(scoped_message, " — ", parts: 2) do
      [why, fix] -> {why, fix}
      [why] -> {why, Catalog.fetch!(code).fix_category}
    end
  end

  defp scope_message(message, :turn), do: message

  defp scope_message(message, :domain_pure) do
    String.replace(message, "inside turn/3", "inside a `Crank.Domain.Pure` function")
  end

  defp scope_message(message, {:domain_pure, label}) when is_binary(label) do
    String.replace(
      message,
      "inside turn/3",
      "inside a `Crank.Domain.Pure` function (#{label})"
    )
  end

  # ── Matcher predicates ────────────────────────────────────────────────────

  # `{:module, "Repo"}` matches the canonical name `Repo` and any
  # alias whose terminal segment is `Repo` — `MyApp.Repo`,
  # `OtherApp.Persistence.Repo`, etc. The Phoenix convention places
  # the Repo under the app namespace; without the suffix match the
  # static layer would miss every Phoenix-style call site.
  defp matches?({:module, name}, ast) do
    case module_name(ast) do
      nil -> false
      module -> module == name or String.ends_with?(module, "." <> name)
    end
  end

  # `{:prefix, "Ecto"}` matches `Ecto` and `Ecto.Query` (third-party
  # libraries don't usually appear under a user namespace; if they
  # did, the user is doing something unusual and explicit).
  defp matches?({:prefix, name}, ast) do
    case module_name(ast) do
      nil -> false
      module -> module == name or String.starts_with?(module, name <> ".")
    end
  end

  defp matches?({:erlang, atom_name}, ast), do: erlang_module(ast) == atom_name

  defp matches?({:mfa, {Kernel, fun, arity}}, ast), do: kernel_call?(ast, fun, arity)

  defp matches?({:mfa, {mod, fun, arity}}, ast) do
    case ast do
      {{:., _, [{:__aliases__, _, parts}, ^fun]}, _, args}
      when length(args) == arity ->
        Enum.join(parts, ".") == inspect(mod)

      {{:., _, [^mod, ^fun]}, _, args} when length(args) == arity ->
        true

      _ ->
        false
    end
  end

  defp matches?({:mfa_any_arity, {mod, fun}}, ast) do
    case ast do
      {{:., _, [{:__aliases__, _, parts}, ^fun]}, _, _} ->
        Enum.join(parts, ".") == inspect(mod)

      {{:., _, [^mod, ^fun]}, _, _} ->
        true

      _ ->
        false
    end
  end

  defp matches?({:special_form, name}, ast), do: special_form?(ast, name)

  # ── AST shape helpers ─────────────────────────────────────────────────────

  defp module_name({{:., _, [{:__aliases__, _, parts}, _fun]}, _, _})
       when is_list(parts) do
    Enum.map_join(parts, ".", &Atom.to_string/1)
  end

  defp module_name(_), do: nil

  defp erlang_module({{:., _, [erlang_atom, _fun]}, _, _})
       when is_atom(erlang_atom),
       do: erlang_atom

  defp erlang_module(_), do: nil

  defp kernel_call?({fun, _, args}, fun, arity)
       when is_atom(fun) and is_list(args) and length(args) == arity,
       do: true

  defp kernel_call?(
         {{:., _, [{:__aliases__, _, [:Kernel]}, fun]}, _, args},
         fun,
         arity
       )
       when is_atom(fun) and is_list(args) and length(args) == arity,
       do: true

  defp kernel_call?({{:., _, [Kernel, fun]}, _, args}, fun, arity)
       when is_atom(fun) and is_list(args) and length(args) == arity,
       do: true

  defp kernel_call?(_, _, _), do: false

  defp special_form?({name, _, args}, name) when is_atom(name) and is_list(args), do: true
  defp special_form?(_, _), do: false
end
