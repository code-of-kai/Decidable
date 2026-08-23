defmodule Crank.Application do
  @moduledoc """
  Crank's OTP application.

  Started automatically when `:crank` is in the host project's
  `:extra_applications` or `:applications` list. It starts exactly one child:

    * **`Crank.TaskSupervisor`** — a dedicated `Task.Supervisor` used by
      `Crank.Server` Mode B (when `turn_timeout` is configured) to spawn
      worker tasks that can be killed from outside on timeout. Always
      available wherever Crank is loaded; users do not need to add it to
      their own supervision tree.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Task.Supervisor, name: Crank.TaskSupervisor, max_children: 10_000}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Crank.Supervisor)
  end
end
