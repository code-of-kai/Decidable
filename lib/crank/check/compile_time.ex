defmodule Crank.Check.CompileTime do
  @moduledoc """
  Compile-time check that flags impure calls inside `turn/3` clause bodies
  and direct infrastructure references in the module body.

  Registered via `@before_compile Crank.Check.CompileTime` by the `use Crank`
  and `use Crank.Domain.Pure` macros. Cannot be ignored without an explicit
  `# crank-allow:` annotation. Produces a `CompileError` with the rich Crank
  error format on the first unsuppressed violation in the module.

  Scope is **local-only**: walks the module's own AST. Transitive purity
  enforcement (helper modules, third-party deps) is the topology layer's
  responsibility (`Crank.BoundaryIntegration`).

  Shares the blacklist with `Crank.Check.TurnPurity` (the Credo check) via
  `Crank.Check.Blacklist`.
  """

  alias Crank.Check.Blacklist
  alias Crank.Errors
  alias Crank.Suppressions

  defmacro __before_compile__(env) do
    module = env.module
    file = env.file

    scope =
      if Module.get_attribute(module, :__crank_domain_pure__),
        do: :domain_pure,
        else: :turn

    bodies = captured_bodies(module, scope)

    {suppressions, meta_violations} =
      case File.read(file) do
        {:ok, source} ->
          {table, meta} = Suppressions.parse(source)
          # Codex review #28 (2026-05-08): meta-violations
          # (CRANK_META_001..004) describe malformed suppression
          # annotations themselves and CANNOT be suppressed by the
          # very table they're part of. Surface them as proper
          # violations so the user sees a CompileError instead of
          # silently accepting the broken suppression.
          {table, Suppressions.build_meta_violations(file, meta)}

        _ ->
          {%{}, []}
      end

    violations = meta_violations ++ check_bodies(bodies, file, suppressions, scope)

    case violations do
      [] ->
        :ok

      [first | _] ->
        raise Errors.to_compile_error(first)
    end

    quote do: :ok
  end

  @doc """
  `@on_definition` callback. Called by Elixir for every function defined
  in a module that registers `@on_definition Crank.Check.CompileTime`.

  Also captures `defmacro`/`defmacrop` bodies in domain-pure modules: a macro
  body is the module's own AST, and wrapping a blacklisted call in a local macro
  would otherwise walk straight past every static check.

  Captures the body AST when the definition is `turn/3`, so the
  `@before_compile` hook can walk it for blacklisted calls. For modules
  marked `@__crank_domain_pure__`, every `def` and `defp` body is captured
  (since pure helpers must themselves be pure), paired with its
  `{name, arity}` in `:__crank_domain_pure_bodies__` so the diagnostic can
  name the offending helper. `turn/3` bodies stay bare in
  `:__crank_turn_bodies__`, which `Crank.Typing` consumes with that shape.

  Elixir's `@on_definition` protocol calls `__on_definition__/6` (not the
  underscore-stripped name).
  """
  def __on_definition__(env, kind, name, args, _guards, body)
      when kind in [:def, :defp, :defmacro, :defmacrop] do
    args = args || []
    arity = length(args)

    cond do
      Module.get_attribute(env.module, :__crank_domain_pure__) ->
        capture(
          env.module,
          :__crank_domain_pure_bodies__,
          {{body, argument_defaults(args)}, {name, arity}}
        )

      kind in [:def, :defp] and name == :turn and arity == 3 ->
        capture(env.module, :__crank_turn_bodies__, body)

      true ->
        :ok
    end

    :ok
  end

  # A macro-defined `turn/3` is unusual but was captured before the
  # def/defp split above; keep walking it rather than silently dropping it.
  def __on_definition__(env, _kind, :turn, args, _guards, body) when length(args) == 3 do
    capture(env.module, :__crank_turn_bodies__, body)
    :ok
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  defp capture(module, attribute, entry) do
    existing = Module.get_attribute(module, attribute) || []
    Module.put_attribute(module, attribute, [entry | existing])
    :ok
  end

  # A default argument is evaluated on every call that omits it, but it lives in
  # the definition HEAD, not the body — so walking the body alone misses
  # `def expire(item, now \\ DateTime.utc_now())`, which is the standard
  # clock-injection idiom and therefore the most likely way a real impurity
  # reaches a module marked `Crank.Domain.Pure`.
  defp argument_defaults(args) do
    Enum.flat_map(args, fn
      {:\\, _meta, [_arg, default]} -> [default]
      _other -> []
    end)
  end

  # ── body checks ───────────────────────────────────────────────────────────

  # `:__crank_turn_bodies__` holds bare `turn/3` bodies because
  # `Crank.Typing.__before_compile__/1` consumes that exact shape.
  # Domain-pure helper bodies carry their `{name, arity}` alongside, so a
  # violation can name the function it was found in. A domain-pure module is
  # walked from both attributes: the second is empty unless a macro-defined
  # `turn/3` landed there.
  defp captured_bodies(module, :domain_pure) do
    domain_pure = Module.get_attribute(module, :__crank_domain_pure_bodies__) || []
    domain_pure ++ captured_bodies(module, :turn)
  end

  defp captured_bodies(module, :turn) do
    module
    |> Module.get_attribute(:__crank_turn_bodies__)
    |> Kernel.||([])
    |> Enum.map(&{{&1, []}, nil})
  end

  defp check_bodies(bodies, file, suppressions, scope) do
    Enum.flat_map(bodies, fn {{body, defaults}, identity} ->
      scope = scope_with_identity(scope, identity)

      # Defaults first: they run before the body does.
      Enum.flat_map(defaults ++ [body], &walk_for_violations(&1, file, suppressions, scope))
    end)
  end

  # The diagnostic scope carries the enclosing function for domain-pure
  # helpers. `turn/3` modules keep the bare `:turn` scope: the blacklist
  # message already says "inside turn/3", so the identity is not new
  # information there.
  defp scope_with_identity(:domain_pure, {name, arity})
       when is_atom(name) and is_integer(arity) do
    {:domain_pure, "#{name}/#{arity}"}
  end

  defp scope_with_identity(scope, _identity), do: scope

  # The historical `register_*` API is kept as no-ops for any external code
  # that referenced them. The actual capture path is now `on_definition/6`.

  @doc false
  def register_turn_body(_module, _body_ast), do: :ok

  @doc false
  def register_module_ref(_module, _ref_ast), do: :ok

  defp walk_for_violations(ast, file, suppressions, scope) do
    {_, violations} =
      Macro.prewalk(ast, [], fn node, acc ->
        case detect_violation(node, file, scope) do
          nil -> {node, acc}
          violation -> {node, accumulate_violation(violation, acc, suppressions)}
        end
      end)

    Enum.reverse(violations)
  end

  defp detect_violation(node, file, scope) do
    case Blacklist.match_call(node) do
      {:violation, code, message, _doc_url} ->
        line = call_line(node) || 0
        {why, fix} = Blacklist.diagnostic_parts(code, message, scope)

        Errors.build(code,
          location: location(file, line, scope),
          why: why,
          fix_category: fix,
          violating_call: extract_call_info(node)
        )

      nil ->
        case discard_form(node) do
          {:discarded, line, info} ->
            # CRANK_PURITY_002: `_ = <call>` discards a return value
            # inside `turn/3`. Side-effect intent is the only reason to
            # discard a pure return; flag it for review.
            Errors.build("CRANK_PURITY_002",
              location: location(file, line, scope),
              why: discarded_call_why(scope),
              fix_category:
                "remove the discarded call or move it behind wants/2 — discarding a return signals side-effect intent",
              violating_call: info
            )

          :no ->
            nil
        end
    end
  end

  defp accumulate_violation(violation, acc, suppressions) do
    if Suppressions.suppressed?(violation, suppressions) do
      line = violation.location.line
      suppression = Map.get(suppressions, line)

      if suppression do
        Suppressions.emit_suppression_telemetry(violation, suppression)
      end

      acc
    else
      [violation | acc]
    end
  end

  # Recognises the `_ = <call>` pattern. We only fire CRANK_PURITY_002 for
  # local-call discards — remote-call discards whose target is impure are
  # already flagged by Blacklist with a more specific code, and the prewalk
  # visits the inner call anyway. Pure remote-call discards (e.g.
  # `_ = Map.get(memory, :x)`) are also valid signals but produce noise on
  # legitimate idioms; v1 keeps 002 scoped to local-call discards.
  defp discard_form({:=, meta, [{:_, _, _}, rhs]}) when is_list(meta) do
    case rhs do
      {fun, _, args}
      when is_atom(fun) and is_list(args) and fun not in [:., :__aliases__, :{}, :%{}, :__block__] ->
        line = Keyword.get(meta, :line, 0)
        info = %{module: Kernel, function: fun, arity: length(args)}
        {:discarded, line, info}

      _ ->
        :no
    end
  end

  defp discard_form(_), do: :no

  defp discarded_call_why(:turn), do: "A return value is discarded inside turn/3."

  defp discarded_call_why(:domain_pure),
    do: "A return value is discarded inside a `Crank.Domain.Pure` function."

  defp discarded_call_why({:domain_pure, label}) when is_binary(label),
    do: "A return value is discarded inside a `Crank.Domain.Pure` function (#{label})."

  defp location(file, line, scope) do
    case function_label(scope) do
      nil -> %{file: file, line: line}
      label -> %{file: file, line: line, function: label}
    end
  end

  defp function_label({:domain_pure, label}) when is_binary(label), do: label
  defp function_label(_scope), do: nil

  # ── helpers ──────────────────────────────────────────────────────────────

  defp call_line({{:., meta, _}, _, _}) when is_list(meta), do: Keyword.get(meta, :line)
  defp call_line({_fun, meta, _args}) when is_list(meta), do: Keyword.get(meta, :line)
  defp call_line(_), do: nil

  defp extract_call_info({{:., _meta, [{:__aliases__, _, parts}, fun]}, _, args})
       when is_list(parts) and is_atom(fun) and is_list(args) do
    %{module: Module.concat(parts), function: fun, arity: length(args)}
  end

  defp extract_call_info({{:., _meta, [erlang_mod, fun]}, _, args})
       when is_atom(erlang_mod) and is_atom(fun) and is_list(args) do
    %{module: erlang_mod, function: fun, arity: length(args)}
  end

  defp extract_call_info({fun, _meta, args}) when is_atom(fun) and is_list(args) do
    %{module: Kernel, function: fun, arity: length(args)}
  end

  defp extract_call_info(_), do: nil
end
