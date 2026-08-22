defmodule Crank.Recovery do
  @moduledoc false
  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank],
    exports: [Store, Store.ETS, Snapshot.ETS]
end
