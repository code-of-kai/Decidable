defmodule Crank.Domain.Pure do
  @moduledoc """
  Marks a non-Crank helper module as part of the pure domain layer.

  `use Crank.Domain.Pure` is the parallel of `use Crank` for plain helper
  modules — modules that aren't FSMs themselves, but contain pure logic that
  domain code is allowed to call. Helpers marked with this module are subject
  to the same call-site purity enforcement as `turn/3` clauses (every public
  and private function body is walked by `Crank.Check.CompileTime`), and they
  participate in the topology check as `:domain` boundaries (Boundary refuses
  cross-boundary references from `:domain` to infrastructure modules).

  ## Example

      defmodule MyApp.PriceMath do
        use Crank.Domain.Pure

        def with_tax(amount, rate) do
          Decimal.mult(amount, Decimal.add(1, rate))
        end
      end

  ## What this gives you

    * The module is tagged as a `Boundary` with `type: :strict` and
      `deps: [Crank]` (see "Boundary deps" below for why `Crank` is always
      present). Cross-boundary references from this helper to anything that
      isn't on the deps list are rejected by `mix compile.crank`.
    * Every `def` **and** `defp` body in the module is captured by
      `@on_definition` and walked by `Crank.Check.CompileTime` for
      blacklisted impure calls. A `Repo.insert!` inside this module fails at
      compile time with `CRANK_PURITY_001`, the same as if it had been
      written inside `turn/3`. The diagnostic names the offending helper
      (`with_tax/2`), not `turn/3`, because this module has no `turn/3`.
    * The `# crank-allow:` source-comment suppression mechanism applies here
      identically to `use Crank` modules.

  ## When to use this vs. `use Crank`

  Use `Crank.Domain.Pure` for any module that contains pure domain logic
  called from a Crank FSM but is not itself an FSM: pricing math, validation
  helpers, translation functions, etc. Use `use Crank` when the module *is*
  the FSM (implements `start/1`, `turn/3`).

  Marking a module with `use Crank.Domain.Pure` is a deliberate, reviewable
  declaration. Code reviewers should verify the helper actually is pure
  before accepting the marker — the marker tells static analysis to trust
  the module, but does not itself make the module pure. (See "Deliberate
  sabotage" in the Coverage model section of `purity-enforcement.md`.)

  ## Boundary deps

  The generated boundary always lists `{Crank, :compile}` as a dependency,
  because `use Crank.Domain.Pure` itself expands into references to `Crank`
  and `Crank.Check.CompileTime`; a `:strict` boundary without it would fail
  its own expansion. The grant is deliberately **compile-time only**:
  expanding the macro is the whole of what a pure helper needs, and a
  compile-time grant is what an ancestor boundary can hand down as
  `deps: [{Crank, :compile}]` without also handing down the right to call
  the framework at runtime. A helper that does call Crank at runtime must
  say so with `deps: [Crank]`; until it does, the reference is reported as
  `CRANK_DEP_005`. `Crank` exports only its core modules — it does not
  implicitly cover `Crank.Recovery`, `Crank.Server`, or `Crank.Durable`.

  `use Crank` (the FSM macro) injects a *runtime* `Crank` dependency
  instead: an FSM lives inside Crank's runtime and legitimately calls into
  it, whereas a pure helper does not.

  To allow further dependencies, pass Boundary's standard `:deps` and
  `:exports`:

      use Crank.Domain.Pure, deps: [MyApp.OtherHelper], exports: [MyApp.Money]

  `:boundary_deps` and `:boundary_exports` are accepted as compatibility
  aliases for the same two options. Passing a standard option *and* its
  alias together is ambiguous and raises `ArgumentError` at compile time
  rather than silently preferring one spelling.

  The remaining Boundary options `:type` (default `:strict`), `:check`,
  `:classify_to`, `:top_level?`, and `:dirty_xrefs` are passed through
  as given:

      use Crank.Domain.Pure, type: :relaxed
  """

  @passthrough_opts [:check, :classify_to, :top_level?, :dirty_xrefs]

  defmacro __using__(opts) do
    boundary_opts = build_boundary_opts(opts)

    quote location: :keep do
      # Persistent topology marker. `Mix.Tasks.Compile.Crank` reads this
      # via `module.__info__(:attributes)` to identify Crank-domain
      # modules and emit `CRANK_DEP_002` when they reference unclassified
      # first-party helpers.
      #
      # `accumulate: true` makes the marker tamper-resistant — see the
      # rationale in `Crank.__using__/1`.
      Module.register_attribute(__MODULE__, :__crank_domain__, accumulate: true, persist: true)
      @__crank_domain__ true

      use Boundary, unquote(boundary_opts)

      Module.put_attribute(__MODULE__, :__crank_domain_pure__, true)

      @on_definition Crank.Check.CompileTime
      @before_compile Crank.Check.CompileTime

      # Domain-pure helper bodies are captured as `{body, {name, arity}}` so
      # the diagnostic can name the offending function. They are kept out of
      # `:__crank_turn_bodies__` deliberately: that attribute holds bare
      # `turn/3` bodies and is consumed by `Crank.Typing` with that shape.
      Module.register_attribute(__MODULE__, :__crank_domain_pure_bodies__, accumulate: false)
    end
  end

  @doc false
  @spec build_boundary_opts(keyword(), :compile | :runtime) :: keyword()
  def build_boundary_opts(opts, crank_dep_mode \\ :compile)
      when crank_dep_mode in [:compile, :runtime] do
    user_deps = exclusive_opt!(opts, :deps, :boundary_deps)
    exports = exclusive_opt!(opts, :exports, :boundary_exports)
    type = Keyword.get(opts, :type, :strict)

    extra = Keyword.take(opts, @passthrough_opts)

    # Always add `Crank` to the deps list. `use Crank` / `use Crank.Domain.Pure`
    # expand into references to `Crank`, `Crank.Check.CompileTime`, `Crank.Typing`.
    # `Crank` is a declared relaxed boundary that exports those core modules; it
    # does not implicitly cover Recovery, Server, or Durable. Domain machines
    # that call those shells must list them in `deps:`. Boundary is topology,
    # not purity or security.
    #
    # The injected grant is compile-time only for `Crank.Domain.Pure`, because
    # macro expansion is all a pure helper needs from Crank. A runtime grant
    # would be strictly wider than the helper's need AND would defeat an
    # ancestor boundary that grants only `{Crank, :compile}` — Boundary requires
    # the nested boundary's dep to be covered by the ancestor's, and a runtime
    # dep is not covered by a compile-time one. `use Crank` passes `:runtime`
    # because an FSM does live inside Crank's runtime.
    #
    # A user-written `Crank` entry — in any spelling, at any mode — replaces
    # the injected one; deciding the mode is then the user's call.
    deps_with_crank =
      if crank_listed?(user_deps), do: user_deps, else: [crank_dep(crank_dep_mode) | user_deps]

    [type: type, deps: deps_with_crank, exports: exports] ++ extra
  end

  defp crank_dep(:compile), do: {Crank, :compile}
  defp crank_dep(:runtime), do: Crank

  # `__using__/1` receives the option list as AST, so an explicitly written
  # `deps: [Crank]` arrives as `{:__aliases__, _, [:Crank]}`, not the atom, and
  # `deps: [{Crank, :compile}]` arrives as a two-tuple whose first element is
  # that alias node. Every spelling must count as "already listed", or the
  # generated boundary would carry `Crank` twice at two different modes.
  defp crank_listed?(deps) when is_list(deps), do: Enum.any?(deps, &crank_dep?/1)
  defp crank_listed?(_), do: false

  defp crank_dep?({dep, mode}) when is_atom(mode), do: crank_dep?(dep)
  defp crank_dep?(Crank), do: true
  defp crank_dep?({:__aliases__, _meta, [:Crank]}), do: true
  defp crank_dep?(_), do: false

  # The standard Boundary spelling and the Crank-era alias mean the same
  # thing. Accepting both silently would make `deps: [A], boundary_deps: [B]`
  # resolve to whichever branch was written first — a silent loss of a
  # declared dependency. Reject the ambiguity instead.
  defp exclusive_opt!(opts, standard, alias_key) do
    case {Keyword.fetch(opts, standard), Keyword.fetch(opts, alias_key)} do
      {{:ok, _}, {:ok, _}} ->
        raise ArgumentError,
              "use only one of #{inspect(standard)} or #{inspect(alias_key)} in " <>
                "`use Crank.Domain.Pure` — they set the same Boundary option"

      {{:ok, value}, :error} ->
        value

      {:error, {:ok, value}} ->
        value

      {:error, :error} ->
        []
    end
  end
end
