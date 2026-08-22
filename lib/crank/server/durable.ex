defmodule Crank.Server.Durable do
  @moduledoc """
  Public Durable process API. Adapter implementation is internal.
  """
  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank, Crank.Recovery, Crank.Server]
end
