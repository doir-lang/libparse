# libparse

Reusable, LSP-first, early-error-recovery parsing library for `-betterC` D (LDC), storing parsed CSTs, source text, diagnostics, and quick-fixes directly in `libECRS` (`ecrs.context.Context`).

## Modules

- `parse.grammar`: Committed/predictive PEG + Pratt precedence-climbing IR (including `ternary`), scoped captures/backreferences (`scanUntilBackref` peephole + static `FIRST` propagation), indentation/alignment layout ops, scoped mode flags, named CST fields, stateless and backtrack-safe context lexical hooks, static grammar checks (`FIRST`/`FOLLOW` sets, disjoint predictive dispatch, prefix-shadowing, unreachable-alternative, uncommitted-keyword, unbound-backreference, undefined-hook, and left-recursion diagnostics), and bytecode compiler.
- `parse.peg`: Self-hosted `.peg` grammar loader parsed through `libparse` itself into an ECRS CST (with a fixed-point bootstrap verified against `tests/fixtures/peg.peg`), supporting parameterized template rules, `@skip` / `@default_skip` automatic trivia, `@word` / `` `kw` `` / `@keyword` / `<reserved>` keywords, `/=` / `=/` / `<super>` / `<never>` composition, bounded repetition (`{m,n}`), case-insensitive literals (`'...'i`), char-class subtraction (`[... -- ...]`), Unicode `\p{...}` classes, named fields (`field:expr`), captures/backreferences (`$q=...`, `$q`, `i$q`), layout/flag annotations (`@align`, `@indent`, `@with`, `@without`, `@indent_policy`), cut/custom errors (`^`, `^"msg"`, `^label("msg")`), recovery (`~label(...)`, `<until>`, `<sync>`), `@expect`, `@hook`, `@pratt` / `@extend`, declarative `@fixit` blocks, `@semantic(kind)`, `@action(name)`, and verbatim inline `{ ... }` action blocks.
- `parse.cst`: ECRS-backed lossless Green/Red CST (`SyntaxNode` with `fieldId`, `Children`, `Parent`, `DocumentTokens`, `DocumentSource`, `DiagnosticInfo`, `DocumentDiagnostics`), compact token-table and expanded entity storage modes (`CstStorageMode`), named field queries (`fieldOf`, `findChildByField`, `countChildrenByField`), `ecrs.tree.View` integration, verbatim round-trip printing, and delimiter/raw-string/indentation-safe incremental anchor replacement.
- `parse.vm`: Tail-call threaded 8-byte parsing-machine bytecode VM with literal/trivia/scan/keyword-set/backreference superinstructions, backtrackable persistent context arena (zero cost on context-free grammars), cut/commit, labeled failure recovery preserving partial CST nodes, built-in Pratt precedence climbing, stateless and context-aware lexical hooks, bounded 1-2 token automatic typo repair, and ECRS incremental reparsing.
- `parse.action`: Runtime semantic action dispatch and ECRS tree reduction supporting `@action(name)` hooks, rule-name overrides, and verbatim inline `{ ... }` action blocks bound through external interpreter or compile-once JIT callbacks.
- `parse.fixit`: Example-based `bad` -> `good` diagnostics and quick-fixes declared directly in `.peg` files via `@fixit` blocks (or built programmatically), with Tier-1 failure fingerprints, Tier-2 failure-only error productions capturing metavariable subtrees and splicing verbatim spans/trivia, and build-time self-verification with collision detection.
- `parse.editor`: Transport-free LSP query layer (semantic tokens, folding ranges including automatic `@indent`/`@align` block folds, document symbols, node-at-offset) and `libdiagnose` Ariadne rendering.
- `parse.query`: Optional demand-driven incremental query layer built on `ecrs.query` (`ParseEngine`, incremental CST change hooks, memoized semantic tokens / folding ranges / document symbols / diagnostics with early cutoff, and parallel multi-document `demandEach`), kept out of core `parse.*` modules so zero-overhead batch parsing stays decoupled.
- `parse.codegen`: Phase-1 typed ECRS CST binding generator emitting `-betterC` D modules with strongly-typed `RuleId` and `FieldId` enums, layout checks, typed CST wrapper structs, direct child / named field / Pratt operand accessors, and compile-time checked `@action(name)` registration helpers (also exposed via the `parse-codegen` CLI).
- `parse.capi` + `include/libparse.h`: Thin C99 embedding ABI for `DOIR`, `.doir` libraries, `creek`, and C/C++ callers.

## Documentation

- [Writing `libparse` PEG Grammars](docs/grammar-tutorial.md): Step-by-step guide to `.peg` syntax, annotations, cut/recovery, Pratt expressions, lexical hooks, self-verified fix-its, and ECRS incremental reparsing.

## Example

```d
parse.grammar.Grammar grammar;
scope(exit) parse.grammar.free(grammar);
auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'hello' ' ' [a-z]+ !.\n");
scope(exit) parse.peg.free(loaded);
assert(loaded.ok);
auto compiled = parse.grammar.compileGrammar(grammar);
scope(exit) parse.grammar.free(compiled);
assert(compiled.ok);
auto parsed = parse.vm.parseDocument(compiled, "hello world");
scope(exit) parse.vm.free(parsed);
assert(parsed.ok);
```

## Testing & Tools

```sh
dub test --compiler=ldc2
python3 tools/doctest.py
python3 tools/lint.py
python3 tools/coverage.py
python3 tools/wasi.py --node --single-threaded
python3 tools/wasi.py --node
dub run --config=codegen --compiler=ldc2 -- --module=my.cst tests/fixtures/doir.peg
dub run --config=benchmark --build=release --compiler=ldc2
```
