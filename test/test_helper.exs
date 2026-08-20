# `:property` is opt-in. `mix test` stays a unit/integration gate;
# `mix test.prop` (or `mix test --include property`) runs the StreamData
# suite. `CRANK_PROP_RUNS` controls iteration count at compile time of
# the property modules (default 100).
ExUnit.start(exclude: [:property])
