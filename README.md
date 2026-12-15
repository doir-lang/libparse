# libparse

Reusable, LSP-first, early-error-recovery parsing library for `-betterC` D (LDC), storing parsed CSTs, source text, diagnostics, and quick-fixes directly in `libECRS` (`ecrs.context.Context`).

## Modules

- `parse.grammar`: Committed/predictive PEG + Pratt precedence-climbing IR, lexical hook callbacks, static grammar checks (`FIRST`/`FOLLOW` sets, disjoint predictive dispatch, prefix-shadowing, unreachable-alternative, uncommitted-keyword, and left-recursion diagnostics), and bytecode compiler.
- `parse.peg`: Self-hosted `.peg` grammar loader parsed through `libparse` itself into an ECRS CST (with a fixed-point bootstrap verified against `tests/fixtures/peg.peg`), supporting Unicode character classes, grammar extension merging, cut (`^`), labeled cut (`^label`), recovery (`~label(...)`), embedded `@pratt` / `@extend` precedence tables, declarative `@fixit` blocks, rule metadata annotations (`@semantic(kind)`, `@action(name)`), and verbatim inline `{ ... }` action blocks.
- `parse.cst`: ECRS-backed lossless Green/Red CST (`SyntaxNode`, `Children`, `Parent`, `DocumentTokens`, `DocumentSource`, `DiagnosticInfo`, `DocumentDiagnostics`), compact token-table and expanded entity storage modes (`CstStorageMode`), `ecrs.tree.View` integration, verbatim round-trip printing, and balanced-delimiter / top-level incremental anchor replacement.
- `parse.vm`: Tail-call threaded 8-byte parsing-machine bytecode VM with literal/trivia/scan superinstructions, cut/commit, labeled failure recovery preserving partial CST nodes, built-in Pratt precedence climbing, lexical hooks, bounded 1-2 token automatic typo repair, and ECRS incremental reparsing.
- `parse.action`: Runtime semantic action dispatch and ECRS tree reduction supporting `@action(name)` hooks, rule-name overrides, and verbatim inline `{ ... }` action blocks bound through external interpreter or compile-once JIT callbacks.
- `parse.fixit`: Example-based `bad` -> `good` diagnostics and quick-fixes declared directly in `.peg` files via `@fixit` blocks (or built programmatically), with Tier-1 failure fingerprints, Tier-2 failure-only error productions capturing metavariable subtrees and splicing verbatim spans/trivia, and build-time self-verification with collision detection.
- `parse.editor`: Transport-free LSP query layer (semantic tokens, folding ranges, document symbols, node-at-offset) and `libdiagnose` Ariadne rendering.
- `parse.query`: Optional demand-driven incremental query layer built on `ecrs.query` (`ParseEngine`, incremental CST change hooks, memoized semantic tokens / folding ranges / document symbols / diagnostics with early cutoff, and parallel multi-document `demandEach`), kept out of core `parse.*` modules so zero-overhead batch parsing stays decoupled.
- `parse.codegen`: Phase-1 typed ECRS CST binding generator emitting `-betterC` D modules with strongly-typed `RuleId` enums, layout checks, typed CST wrapper structs, child/Pratt operand accessors, and compile-time checked `@action(name)` registration helpers (also exposed via the `parse-codegen` CLI).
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
