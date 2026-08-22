defmodule Crank.Mix do
  @moduledoc false
  use Boundary, top_level?: true, type: :strict, deps: [Crank, Mix]
end
