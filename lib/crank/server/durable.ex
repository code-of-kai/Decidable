defmodule Crank.Server.Durable do
  @moduledoc """
  Durable `gen_statem` facade. One named process per `machine_id`, fenced
  by `Crank.Recovery.Store` compare-and-set.

  Public functions are `start_link/5` and `child_spec/1`. Callers talk to a
  running process with `Crank.Server.turn/3`, `turn_with_engine/3`,
  `cast/2`, `reading/2`, `sync_clock/2`, and `stop/3`. There is no Durable
  snapshot or resume API.

  `:name` is required and is acquired by `:gen_statem.start_link/4` before
  `Store.load/2`. The same `machine_id` must always use the same stable
  name; compare-and-set is a fence, not a lease. `child_spec/1` id is
  `{Crank.Server.Durable, machine_id}`. Restart is always `:transient`.
  Shutdown defaults to `5000` and may be overridden. A non-transient
  restart override is rejected.

  The child spec start wrapper maps only the exact initial compare-and-set
  conflict `{:shutdown, {:crank_store_conflict, machine_id, expected}}` to
  `:ignore`. Direct `start_link/5` keeps that error. A loaded
  `engine: {:off, _}` recovery itself returns `:ignore`.

  `Crank.Server.stop(server, :normal)` is a pause: the store row stays
  running and a `:transient` supervisor does not restart the child.
  """

  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank, Crank.Recovery, Crank.Server]

  alias Crank.Recovery.Store
  alias Crank.Server.Durable.Adapter

  @typedoc "A pid, registered name, or `{name, node}` tuple."
  @type server :: GenServer.server()

  @typedoc "Return value of `start_link/5`."
  @type on_start :: {:ok, pid()} | :ignore | {:error, term()}

  @forbidden_opts [:journal, :id, :resource_limits]

  @doc """
  Starts a durable machine. Arity is exactly 5.

  `opts` must include `:name`. Also accepted: `:clock`, `:delivery`, and
  valid `:gen_statem.start_link/4` options. `:journal`, `:id`, and
  `:resource_limits` are rejected.
  """
  @spec start_link(Store.t(), Store.machine_id(), module(), term(), keyword()) :: on_start()
  def start_link(store, machine_id, module, args, opts) when is_list(opts) do
    opts = reject_forbidden!(opts)
    {name, opts} = Keyword.pop(opts, :name)

    if name in [nil, false] do
      {:error, {:crank_durable_name_required, machine_id}}
    else
      {clock, opts} = Keyword.pop(opts, :clock, {Crank.Clock.Native, nil})
      {delivery, opts} = Keyword.pop(opts, :delivery, :at_least_once)
      {_shutdown, gen_opts} = Keyword.pop(opts, :shutdown)
      {_restart, gen_opts} = Keyword.pop(gen_opts, :restart)

      arg = %{
        store: store,
        machine_id: machine_id,
        module: module,
        args: args,
        clock: Adapter.normalize_clock(clock),
        delivery: Adapter.normalize_delivery(delivery)
      }

      do_start(name, arg, gen_opts)
    end
  end

  @doc """
  Supervisor child spec.

      children = [
        {Crank.Server.Durable, {store, machine_id, MyApp.Machine, args, [name: :m]}}
      ]

  `:restart` and `:shutdown` are spec fields and are not forwarded to
  `start_link/5`. Restart must be `:transient`.
  """
  @spec child_spec({Store.t(), Store.machine_id(), module(), term(), keyword()}) ::
          Supervisor.child_spec()
  def child_spec({store, machine_id, module, args, opts}) when is_list(opts) do
    {restart, opts} = Keyword.pop(opts, :restart, :transient)

    if restart != :transient do
      raise ArgumentError,
            "Crank.Server.Durable restart must be :transient, got: #{inspect(restart)}"
    end

    {shutdown, opts} = Keyword.pop(opts, :shutdown, 5_000)

    %{
      id: {__MODULE__, machine_id},
      start: {__MODULE__, :start_supervised, [store, machine_id, module, args, opts]},
      restart: :transient,
      shutdown: shutdown
    }
  end

  @doc false
  @spec start_supervised(Store.t(), Store.machine_id(), module(), term(), keyword()) ::
          on_start()
  def start_supervised(store, machine_id, module, args, opts) when is_list(opts) do
    case start_link(store, machine_id, module, args, opts) do
      {:error, {:shutdown, {:crank_store_conflict, ^machine_id, _expected}}} ->
        :ignore

      other ->
        other
    end
  end

  defp reject_forbidden!(opts) do
    bad = Enum.filter(@forbidden_opts, &Keyword.has_key?(opts, &1))

    if bad == [] do
      opts
    else
      raise ArgumentError,
            "Crank.Server.Durable rejects #{inspect(bad)} (no journal/id/resource_limits v1)"
    end
  end

  defp do_start({:via, _, _} = name, arg, gen_opts) do
    :gen_statem.start_link(name, Adapter, arg, gen_opts)
  end

  defp do_start({:global, _} = name, arg, gen_opts) do
    :gen_statem.start_link(name, Adapter, arg, gen_opts)
  end

  defp do_start({:local, _} = name, arg, gen_opts) do
    :gen_statem.start_link(name, Adapter, arg, gen_opts)
  end

  defp do_start(name, arg, gen_opts) when is_atom(name) do
    :gen_statem.start_link({:local, name}, Adapter, arg, gen_opts)
  end
end
