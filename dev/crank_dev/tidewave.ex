defmodule CrankDev.Tidewave do
  @moduledoc """
  Dev-only `Plug` wrapper that gives this non-Phoenix project the code
  reloading Tidewave performs only for Phoenix apps.

  `Tidewave.MCP.Tools.Eval` reloads before every evaluation, but only when a
  Phoenix endpoint is present:

      # deps/tidewave/lib/tidewave/mcp/tools/eval.ex
      if endpoint = assigns[:phoenix_endpoint] do
        Phoenix.CodeReloader.reload(endpoint)
      end

  Crank has no endpoint, so that branch never runs and the MCP node keeps
  answering from whatever code it loaded at boot. That failure is invisible:
  the answer is confident, well-formed, and about code that no longer exists.
  Observed 2026-08-23 — the node reported `Crank.Domain.Pure` injecting
  `deps: [Crank]` hours after the source had been changed to
  `deps: [{Crank, :compile}]`.

  This wrapper recompiles before delegating, and **refuses the request** when
  the recompile fails, so staleness surfaces as an error instead of a wrong
  answer. A failed in-VM recompile is a real case rather than a theoretical
  one: a live node cannot always recompile past a changed struct definition
  (the compiler expands structs from the *loaded* module), and the only cure
  is `systemctl --user restart crank-tidewave.service`.

  Wired in `mix.exs`'s `tidewave` alias. Dev-only: `dev/` is on
  `elixirc_paths/1` for `:dev` alone and is not in the package `files:` list.
  """

  use Boundary, type: :relaxed, deps: [], exports: []

  @behaviour Plug

  @impl Plug
  def init(opts), do: Tidewave.init(opts)

  @impl Plug
  def call(conn, config) do
    case reload() do
      :ok ->
        Tidewave.call(conn, config)

      {:error, message} ->
        refuse(conn, "The project could not be recompiled.\n\n#{message}")

      {:compile_error, _} ->
        refuse(conn, compile_error_message())

      {:stale_node, message} ->
        refuse(conn, stale_node_message(message))
    end
  end

  defp refuse(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.send_resp(503, body)
    |> Plug.Conn.halt()
  end

  @doc """
  Recompiles the project in this VM, serialised across concurrent requests.

  Returns `:ok` (including when there was nothing to do) or `{:error, message}`.
  """
  @spec reload() :: :ok | {:error, String.t()} | {:compile_error, nil} | {:stale_node, String.t()}
  def reload do
    # `Mix.Task.run/2` is not safe to run concurrently with itself. MCP requests
    # from a single agent are effectively serial, but two sessions against one
    # node are not, so take a lock rather than assume.
    :global.trans({__MODULE__, self()}, &compile/0, [node()], 50)
    |> case do
      :aborted -> {:error, "could not acquire the compile lock"}
      other -> other
    end
  end

  # `IEx.Helpers.recompile/0` is the established in-VM Mix recompile and is what
  # `iex -S mix` gives a developer. Re-enabling the "compile" task alone is NOT
  # equivalent and silently does nothing: it re-enables the umbrella task while
  # every compiler sub-task (:yecc, :leex, :boundary, :erlang, :elixir, :app)
  # stays disabled, so the run returns `:noop` with a changed file on disk. That was
  # observed here on 2026-08-23 before switching to the helper.
  defp compile do
    cond do
      function_exported?(IEx.Helpers, :recompile, 0) or Code.ensure_loaded?(IEx.Helpers) ->
        case IEx.Helpers.recompile() do
          status when status in [:ok, :noop] -> :ok
          :error -> {:compile_error, nil}
          other -> {:error, "unexpected recompile result: #{inspect(other)}"}
        end

      true ->
        manual_compile()
    end
  rescue
    # A raised exception here is usually the struct trap: the compiler expands
    # structs from the LOADED module, so a live node cannot always recompile
    # past an added field. That one genuinely needs a restart.
    e -> {:stale_node, Exception.message(e)}
  catch
    :exit, reason -> {:error, "compiler exited: #{inspect(reason)}"}
  end

  # Fallback for a node without IEx loaded. Mirrors what the helper does: every
  # compiler sub-task has to be re-enabled, not just the umbrella task.
  defp manual_compile do
    Mix.Task.reenable("compile")
    Mix.Task.reenable("compile.all")
    Enum.each(Mix.Task.Compiler.compilers(), &Mix.Task.reenable("compile.#{&1}"))

    case Mix.Task.run("compile", ["--no-deps-check"]) do
      {status, _diagnostics} when status in [:ok, :noop] -> :ok
      other -> {:error, "unexpected compile result: #{inspect(other)}"}
    end
  end

  # Two different causes need two different remedies. Conflating them sends the
  # reader to the wrong fix — the same defect this project reports as
  # CRANK_DEP_004 vs CRANK_DEP_001 in its own topology diagnostics.
  defp compile_error_message do
    """
    Tidewave refused this request: the project does not compile, so any answer
    would describe code that is not on disk.

    The compiler diagnostics went to this server's output, not to you. To see them:

        mix compile
        journalctl --user -u crank-tidewave.service -n 50

    Fix the compile error and retry; no restart is needed.
    """
  end

  defp stale_node_message(message) do
    """
    Tidewave refused this request: recompiling raised, so this node can no longer
    bring itself in line with the source.

    #{message}

    This is usually the struct trap — the compiler expands structs from the
    LOADED module, so a live node cannot recompile past a changed struct
    definition. A fresh VM compiles the same source cleanly. Restart this one:

        systemctl --user restart crank-tidewave.service
    """
  end
end
