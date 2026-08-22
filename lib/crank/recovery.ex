defmodule Crank.Recovery do
  @moduledoc false
  use Boundary,
    top_level?: true,
    type: :strict,
    deps: [Crank, Crank.Snapshot, Crank.Persistence],
    exports: [Store, Store.ETS, Snapshot.ETS]
end
