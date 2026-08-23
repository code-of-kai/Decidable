# Credo is an optional dev/test dependency for downstream Crank consumers.
# Wrap this module so it only compiles when Credo is available — otherwise
# downstream projects depending on `:crank` would fail to compile here
# because `Credo.Check` is not loaded. The `@before_compile` hook in
# `Crank.Check.CompileTime` covers the same ground at compile time and is
# always available regardless of Credo's presence.
#
# Skip the second condition during a re-load (e.g. when Credo's own scan
# requires this file at runtime); without it the BEAM emits a "redefining
# module" warning every `mix credo` run.
if Code.ensure_loaded?(Credo.Check) and not Code.ensure_loaded?(Crank.Check.TurnPurity) do
  defmodule Crank.Check.TurnPurity do
    @moduledoc """
    Credo check that flags impure calls inside `turn/3` clause bodies, and
    inside every `def`/`defp` body of a `use Crank.Domain.Pure` helper.

    Warning-level early signal — runs at editor save time / `mix credo` time.
    The `@before_compile` hook in `Crank.Check.CompileTime` covers the same
    ground at compile time and produces hard `CompileError`s; both share the
    blacklist via `Crank.Check.Blacklist` and walk the same set of bodies.

    Scope is decided by the enclosing `defmodule`: `use Crank` means only
    `turn/3` is domain code, `use Crank.Domain.Pure` means the whole module
    is. A module that uses neither is not Crank's business and is skipped.

    Suppression: source-adjacent `# crank-allow:` comments (Layer A; see
    `Crank.Suppressions`).
    """

    use Credo.Check,
      base_priority: :high,
      category: :design,
      explanations: [
        check: """
        `turn/3` must be a pure function. Side effects inside `turn/3` break
        the hexagonal architecture boundary: they require infrastructure to run
        tests, and they make the domain model depend on adapters.

        Move side effects to adapters attached via telemetry, or declare them
        as `wants/2` entries for `Crank.Server` to execute.

        See the Hexagonal Architecture guide for the boundary contract, and the
        Transitions and guards guide for what `turn/3` clauses should contain.

        To suppress a specific instance with reason:

            # crank-allow: CRANK_PURITY_004
            # reason: dev-only debug timestamp; never reached in production
            @debug_now DateTime.utc_now()
        """
      ]

    alias Crank.Check.Blacklist
    alias Crank.Errors
    alias Crank.Suppressions
    alias Credo.IssueMeta

    @impl Credo.Check
    def run(%SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      source = SourceFile.source(source_file)
      {suppressions, meta} = Suppressions.parse(source)

      # Codex review #28 (2026-05-08): meta_violations describe the
      # suppression syntax itself and cannot be silenced by the table
      # they're part of. They're carried through `visit/5` so that
      # CRANK_META_* issues only fire on files containing a
      # `use Crank` defmodule — otherwise heredoc-encoded test fixtures
      # or documentation snippets that mention `# crank-allow:` would
      # produce spurious issues despite no real suppression being
      # active in those contexts.
      source_file
      |> Credo.Code.prewalk(&visit(&1, &2, source_file, suppressions, meta, issue_meta))
    end

    defp build_meta_issues(meta_violations, issue_meta) do
      Enum.map(meta_violations, fn %{code: code, line: line, message: message} ->
        format_issue(issue_meta,
          message: "[#{code}] #{message}",
          line_no: line,
          trigger: code
        )
      end)
    end

    # ── Visitor ─────────────────────────────────────────────────────────────

    # Only inspect defmodule blocks that `use Crank` or
    # `use Crank.Domain.Pure`, and walk each according to its own scope.
    defp visit(
           {:defmodule, _meta, [_name, [do: body]]} = ast,
           issues,
           source_file,
           suppressions,
           meta,
           issue_meta
         ) do
      case crank_scope(body) do
        nil ->
          {ast, issues}

        scope ->
          meta_issues = build_meta_issues(meta, issue_meta)
          new_issues = collect_issues(body, scope, source_file, suppressions, issue_meta)
          {ast, issues ++ meta_issues ++ new_issues}
      end
    end

    defp visit(ast, issues, _source_file, _suppressions, _meta, _issue_meta), do: {ast, issues}

    # ── `use Crank` detector ────────────────────────────────────────────────

    # `use Crank.Domain.Pure` is checked first: a module can only be one or
    # the other, and the alias path is the only thing that distinguishes
    # them in source.
    defp crank_scope(body) do
      cond do
        uses?(body, [:Crank, :Domain, :Pure]) -> :domain_pure
        uses?(body, [:Crank]) -> :turn
        true -> nil
      end
    end

    defp uses?({:__block__, _, stmts}, alias_path),
      do: Enum.any?(stmts, &uses?(&1, alias_path))

    defp uses?({:use, _, [{:__aliases__, _, path} | _]}, alias_path), do: path == alias_path
    defp uses?(_ast, _alias_path), do: false

    # ── Definition walker ───────────────────────────────────────────────────

    defp collect_issues({:__block__, _, stmts}, scope, source_file, suppressions, issue_meta) do
      Enum.flat_map(stmts, &collect_issues(&1, scope, source_file, suppressions, issue_meta))
    end

    # `body` is the definition's keyword body (`[do: ...]`, plus any
    # `rescue:`/`catch:`/`after:`/`else:` clauses), all of which run inside
    # the function and so are all walked.
    defp collect_issues({kind, _meta, [head, body]}, scope, source_file, suppressions, issue_meta)
         when kind in [:def, :defp, :defmacro, :defmacrop] and is_list(body) do
      if walk?(kind, definition_identity(head), scope) do
        # The head is walked alongside the body: a default argument is evaluated
        # on every call that omits it, and it lives in the head.
        find_impure_calls(head_defaults(head) ++ [body], source_file, suppressions, issue_meta)
      else
        []
      end
    end

    defp collect_issues(_ast, _scope, _source_file, _suppressions, _issue_meta), do: []

    # In a `use Crank` FSM only `turn/3` is domain code — the module's other
    # functions are its shell. In a domain-pure helper the whole module is
    # domain code, private functions included. This mirrors exactly what
    # `Crank.Check.CompileTime.__on_definition__/6` captures.
    defp walk?(_kind, {:turn, 3}, :turn), do: true

    # Macros are walked in domain-pure modules: a macro body is the module's own
    # AST, so wrapping a blacklisted call in a local `defmacrop` would otherwise
    # be invisible to every static check.
    defp walk?(kind, {_name, _arity}, :domain_pure)
         when kind in [:def, :defp, :defmacro, :defmacrop],
         do: true

    defp walk?(_kind, _identity, _scope), do: false

    defp head_defaults({:when, _meta, [head | _guards]}), do: head_defaults(head)

    defp head_defaults({_name, _meta, args}) when is_list(args) do
      Enum.flat_map(args, fn
        {:\\, _meta, [_arg, default]} -> [default]
        _other -> []
      end)
    end

    defp head_defaults(_head), do: []

    defp definition_identity({:when, _meta, [head | _guards]}), do: definition_identity(head)

    defp definition_identity({name, _meta, args}) when is_atom(name) and is_list(args),
      do: {name, length(args)}

    defp definition_identity({name, _meta, nil}) when is_atom(name), do: {name, 0}
    defp definition_identity(_head), do: nil

    # ── Per-call AST walk ───────────────────────────────────────────────────

    defp find_impure_calls(ast, source_file, suppressions, issue_meta) do
      {_, issues} =
        Macro.prewalk(ast, [], fn node, acc ->
          case Blacklist.match_call(node) do
            {:violation, code, message, doc_url} ->
              {node,
               accumulate(
                 node,
                 code,
                 message,
                 doc_url,
                 acc,
                 source_file,
                 suppressions,
                 issue_meta
               )}

            nil ->
              {node, acc}
          end
        end)

      Enum.reverse(issues)
    end

    defp accumulate(node, code, message, doc_url, acc, source_file, suppressions, issue_meta) do
      line = call_line(node)

      violation =
        Errors.build(code,
          location: %{file: source_file.filename, line: line},
          fix_category: message
        )

      if Suppressions.suppressed?(violation, suppressions) do
        suppression = Map.get(suppressions, line)
        if suppression, do: Suppressions.emit_suppression_telemetry(violation, suppression)
        acc
      else
        issue =
          format_issue(issue_meta,
            message: "[#{code}] #{message}",
            line_no: line,
            trigger: trigger_text(node, doc_url)
          )

        [issue | acc]
      end
    end

    defp call_line({{:., meta, _}, _, _}), do: meta[:line]
    defp call_line({_fun, meta, _args}) when is_list(meta), do: meta[:line]
    defp call_line(_), do: nil

    defp trigger_text(_node, doc_url), do: "see #{doc_url}"
  end
end
