# Dialyzer ignore file.
#
# Each entry is `{file, exact short description}` so a new no_return in
# the same file still fails the gate. mix.exs sets list_unused_filters:
# true, so a stale description fails too.

[
  {"lib/crank/server.ex", "Function handle_worker_timeout/3 has no local return."},
  {"lib/crank/purity_trace/guardian.ex",
   "The created anonymous function only terminates with explicit exception."},
  {"lib/crank/property_test.ex",
   "The pattern variable _other@1 can never match the type, because it is covered by previous clauses."}
]
