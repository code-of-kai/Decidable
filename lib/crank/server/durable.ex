defmodule Crank.Server.Durable do
  @moduledoc false
  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank, Crank.Recovery, Crank.Server]
end
