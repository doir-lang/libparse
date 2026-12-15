# Agent guidelines for libparse

`libparse` (`parse.*`) is a reusable, LSP-first, early-error-recovery parsing library with ECRS-backed lossless CST storage, committed/predictive PEG + Pratt parsing, example-based `bad` -> `good` diagnostics and quick-fixes, a transport-free editor query layer, and a thin C ABI on top of `libfp`, `bc-threads`, `libdiagnose`, and `libecrs` under `-betterC` on LDC.
Read `STYLE.md` before writing or reviewing code.

## Commands

| Check | Command |
| --- | --- |
| Unittests | `dub test --compiler=ldc2` |
| Documentation examples | `python3 tools/doctest.py` |
| Layering, naming, style | `python3 tools/lint.py` |
| Coverage | `python3 tools/coverage.py` |
| wasm32-wasi (single-threaded) | `python3 tools/wasi.py --node --single-threaded` |
| wasm32-wasi (threaded) | `python3 tools/wasi.py --node` |

`tools/lint.py` and `tools/doctest.py` enforce the mechanical rules (imports, naming (in DDoc examples and README code too), assert messages, member functions and `private` members, `bool` and `out` parameters, test annotations and module order, packed conditionals, tab indentation, layering, 70-line functions, recursion bounds, comment formatting and length, Python docstrings and ordering, and public DDoc examples); `python3 tools/lint.py --review` also lists, without failing, findings that need a reader's judgment.

## Toolchain and `-betterC` gotchas

- **LDC only.** `libfp` refuses DMD.
- **`tests/runner.d` is explicit.** `-betterC` has no unittest runner, so add every new module with unittests to `tests/runner.d` or its tests silently do not run.
- **No `Nullable` of a slice.** Return `std.typecons.Nullable` only of a struct or pointer, never a slice or non-aggregate value; otherwise `toHash` pulls in druntime and breaks `-betterC` / MSVC linking.
- **`@nogc nothrow:` propagation.** Do not repeat `@nogc nothrow` on declarations covered by a label (including inside `version` and `static if`), but members of non-template structs/unions and hooks of non-template structs inside functions or `unittest` must state them explicitly.

## Layering

`libfp` is the bottom of the stack; `bc-threads` builds on it; `libdiagnose`, `libECRS`, `libparse`, `Mizu` and `bc-fetch` sit in the middle; `DOIRcore`, `DOIR`, and `creek` build on those.

- `libparse` may depend only on `libfp`, `bc-threads`, `libdiagnose`, and `libecrs` (never `DOIR`, `Mizu`, `bc-fetch`, or `creek`).
- Never import `core.sys.*` or `core.stdc.*` or call OS APIs directly; reach the OS and C runtime through `libfp`.
- **If something is stored, it lives in the ECRS.**
  Store parsed CST nodes, spans, tree links, and attached diagnostics as `ecrs.registry.EntityId` entities and plain-data components in `ecrs.context.Context`, using `ecrs.relation.Relates` for every component holding entity ids and writing components only through `ecrs.context.getForWriting`, `findForWriting`, `ensureComponent`, or `setComponent`.
- Keep all test fixtures self-contained inside `tests/fixtures/`; never reference paths outside this package.

## Verification and bugs

- Give every data structure with invariants a `validateInvariants` function asserted at write and read boundaries.
- Give every stateful structure or input function a seeded test using `fp.algorithms.Random` and `fp.testing.limitAllocations`, verifying refused calls leak nothing and leave arguments intact.
- Keep test coverage as close to 100% as possible (`python3 tools/coverage.py`).
