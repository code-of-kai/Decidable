# Dialyzer ignore file.
#
# Each entry is `{file, exact short description}` so a new no_return in
# the same file still fails the gate. mix.exs sets list_unused_filters:
# true, so a stale description fails too.

[
  {"lib/crank/purity_trace/session.ex",
   "The created anonymous function only terminates with explicit exception."},
  {"lib/crank/server.ex", "Function handle_worker_timeout/3 has no local return."}
]
