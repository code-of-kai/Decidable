defmodule Crank.Server.Durable.Child do
  @moduledoc false
  # Supervisor start MFA. Maps only exact initial CAS-conflict to :ignore.

  alias Crank.Recovery.Store
  alias Crank.Server.Durable

  @spec start_link(Store.t(), Store.machine_id(), module(), term(), keyword()) ::
          Durable.on_start()
  def start_link(store, machine_id, module, args, opts) when is_list(opts) do
    case Durable.start_link(store, machine_id, module, args, opts) do
      {:error, {:shutdown, {:crank_store_conflict, ^machine_id, _expected}}} ->
        :ignore

      other ->
        other
    end
  end
end
