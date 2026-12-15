# Writing `libparse` PEG Grammars

This tutorial walks through building a grammar for `libparse` from a minimal `.peg` file up to committed error recovery, Pratt expressions, lexical hooks, self-verified `bad` -> `good` quick-fixes, and ECRS-backed incremental reparsing.

`libparse`'s own `.peg` loader (`parse.peg`) is self-hosted on `libparse`: every `.peg` file is parsed into a lossless `libECRS` CST before lowering into `parse.grammar.Grammar`.
See `tests/fixtures/peg.peg`, `tests/fixtures/doir.peg`, and `tests/fixtures/doir_plus.peg` for full real-world examples.

---

## 1. Your First Grammar

A `.peg` file is a list of rules of the form `Name <- expression`, with `#` line comments.
By default, the first rule in the file is the start rule.

```peg
# A minimal declaration language.
program <- ws declaration* !.

@top
@symbol
declaration <- 'let' !identContinue ws ident ws '=' ws number ws ';' ws

@token
@semantic(identifier)
ident <- [a-zA-Z_][a-zA-Z0-9_]*
identContinue <- [a-zA-Z0-9_]

@token
@semantic(number)
number <- [0-9]+

@trivia
ws <- ([ \t\r\n] / lineComment)*
@trivia
@semantic(comment)
lineComment <- '//' (![\r\n] .)*
```

A few PEG fundamentals to keep in mind:

- **End of input (`!.`):** PEG rules match a prefix of the input unless you anchor the end with `!.` (not any character).
- **Ordered choice (`A / B`):** PEG tries `A` first and only tries `B` if `A` fails.
  Always place longer prefixes before shorter ones (`'==' / '='`, not `'=' / '=='`), or the static grammar linter will emit a `prefixShadowing` warning.
- **Keyword boundaries (`'let' !identContinue`):** Because PEG has no separate greedy lexer by default, follow keywords with a negative lookahead on identifier-continuation characters so `'let'` never matches the prefix of `letter`.
- **Character classes (`[...]`):** Supports single characters, ASCII and full UTF-8 codepoint ranges (`[a-zA-Z]`, `[À-Ö]`), escapes (`\n`, `\r`, `\t`, `\\`, `\'`, `\"`, `\xHH`, `\uHHHH`, `\UHHHHHHHH`), negation (`[^...]`), and literal `-` at the start or end (`[-+]`).

Loading, compiling, and parsing from D:

```d
parse.grammar.Grammar grammar;
scope(exit) parse.grammar.free(grammar);

auto loaded = parse.peg.parsePegInto(grammar, pegSource);
scope(exit) parse.peg.free(loaded);
assert(loaded.ok);

auto compiled = parse.grammar.compileGrammar(grammar);
scope(exit) parse.grammar.free(compiled);
assert(compiled.ok);

auto parsed = parse.vm.parseDocument(compiled, "let count = 42;\n");
scope(exit) parse.vm.free(parsed);
assert(parsed.ok);

// Every byte, comment, and whitespace span is preserved verbatim in the ECRS CST.
auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
scope(exit) fp.string.free(printed.get);
assert(fp.string.equal(printed.get, "let count = 42;\n"));
```

---

## 2. Rule Annotations and Editor Metadata

You can place `@` annotations immediately above any rule definition in `.peg` text (or configure the same metadata in D via `parse.grammar.setRuleRole`, `setRuleSemantic`, `setRuleDelimiter`, and `setRuleTopLevel`, or in C via `parse_grammar_set_rule_metadata`):

| Annotation | Effect in `libparse` |
| --- | --- |
| `@token` | Collapses all matched bytes of the rule into a single `NodeKind.token` ECRS leaf entity (keeps CSTs compact on identifiers, numbers, strings, and large character classes). |
| `@trivia` | Marks whitespace/comment rules as `NodeKind.trivia`. If a `@trivia` rule contains nested sub-rules (such as `lineComment` or `blockComment` inside `ws`), those comment nodes stay distinct so semantic tokens and folding ranges see them while raw whitespace runs collapse into single trivia leaves. |
| `@inline` | Marks a transparent factoring or lexical helper rule that emits no CST wrapper node (its children attach directly to the caller's node, and pure leaf helpers are bytecode-inlined at compile time). |
| `@top` | Marks a direct top-level item under the start rule as an incremental reparsing anchor and outline item. |
| `@symbol` | Surfaces the rule in `parse.editor.collectDocumentSymbols` (its display name and selection span come from its first `SemanticKind.identifier` descendant). |
| `@fold` | Surfaces multi-line instances of the rule in `parse.editor.collectFoldingRanges`. |
| `@braces`, `@parens`, `@brackets` | Marks balanced `{ ... }`, `( ... )`, or `[ ... ]` containers. Enables both folding ranges and O(edited block) incremental reparsing via `parse.vm.parseIncremental`. |
| `@semantic(kind)` | Sets the rule's `SemanticKind` for `parse.editor.collectSemanticTokens` directly in `.peg` text (`none`, `keyword`, `identifier`, `type`, `function`, `number`, `string`, `comment`, `operator`, `punctuation`, `parameter`, `variable`). |
| `@action(name)` | Attaches a named semantic action hook resolved at runtime through `parse.action.ActionRegistry` (supports dotted names like `@action(calc.sum)`), or tags the dialect/runtime of a trailing inline `{ ... }` action block. |
| `@pratt`, `@pratt(ws)`, `@pratt(none)` | Turns a rule into a built-in Pratt precedence-climbing expression with tightest-first `--` tiers and `\| fixity name <- pattern` arms (`@pratt` defaults to the grammar's `@trivia` rule). |
| `@extend(expr, fixity, anchor)` | Injects a rule as an operator into an existing `@pratt` rule from anywhere (including another `.peg` file), anchored by `top`, `bottom`, `same: target`, `above: target`, or `below: target`. |
| `@fixit(code) { ... }` | Top-level declarative `bad` -> `good` diagnostic and quick-fix block stored directly in `Grammar.fixits` (see Section 9). |

You can also override semantic kinds dynamically from D (for example, when loading an unmodified third-party `.peg` file without `@semantic` annotations):

```d
parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.SemanticKind.identifier);
```

---

## 3. Trivia (Whitespace and Comments)

Unlike a traditional lexer that discards spaces and comments before parsing, `libparse` builds a **lossless** ECRS CST where every source byte — whitespace, newlines, line comments, and block comments — is preserved verbatim so `parse.cst.printLossless` round-trips identically and fix-its or incremental edits never destroy user formatting.

`@trivia` tells `libparse` which rules represent whitespace and comments rather than meaningful syntax.

### Explicit vs. Automatic Trivia

- **In regular PEG rules, trivia is explicit:** `@trivia` does **not** magically insert whitespace skipping between terms of a normal rule (`'let' ws ident` still needs `ws`).
  Explicit placement gives you exact control where whitespace is forbidden (inside tokens, string interpolations, or significant-newline rules).
- **In `@pratt` rules, trivia is automatic:** `@pratt` (with no argument) automatically skips the grammar's default trivia rule around every prefix, infix, and postfix operator.
  The **first** `@trivia` rule declared in `.peg` becomes that grammar-wide default (`Grammar.triviaRule`), so always declare your top-level `ws` rule **before** helper comment rules (or override per rule with `@pratt(myWs)` / `@pratt(none)`, or in D via `parse.grammar.setTriviaRule`).

### Recommended Pattern: Composite `ws` + Comment Sub-Rules

```peg
# Declare the top-level trivia rule FIRST so `@pratt` inherits `ws` automatically.
@trivia
ws <- ([ \t\r\n] / lineComment / blockComment)*

@trivia
@semantic(comment)
lineComment <- '//' (![\r\n] .)*

@trivia
@semantic(comment)
blockComment <- '/*' (!'*/' .)* '*/'
```

Here is what `parse.vm` emits in the ECRS CST for `@trivia` rules:

1. **Zero-byte match (`ws` matches nothing):** Emits **no CST entity at all**, so placing `ws` generously in your grammar never bloats the ECRS store with empty nodes.
2. **Flat trivia match (raw characters only, no nested rules — e.g. `"   \n  "`):** Collapses the entire run into a single `NodeKind.trivia` leaf with `NodeFlag.hasTrivia`, instead of emitting one leaf per byte.
3. **Composite trivia match (nested comment sub-rules — e.g. `"  // note\n  "`):** Keeps `ws` as an internal container holding a collapsed `NodeKind.trivia` leaf for `"  "`, a distinct `lineComment` `NodeKind.trivia` leaf for `"// note"`, and a collapsed `NodeKind.trivia` leaf for `"\n  "`.

Because comment sub-rules stay distinct inside `ws`:
- `parse.editor.collectSemanticTokens` highlights `lineComment` and `blockComment` as `SemanticKind.comment` without highlighting plain spaces.
- `parse.editor.collectFoldingRanges` automatically turns multi-line `blockComment` spans into `FoldingKind.comment` folding ranges.
- `parse.cst.printLossless` still reprints every byte in order.

### Common Idioms & Pitfalls

- **Trailing-trivia convention:** Consume leading `ws` once at the start of your entry rule (`program <- ws item* !.`), then have every token/punctuation rule consume trailing `ws` (see `Spacing` in `tests/fixtures/peg.peg`). That avoids accidental `ws ws` gaps and keeps syntax rules clean.
- **Significant newlines:** If newlines terminate statements (like `Terminator` in `tests/fixtures/doir.peg`), define two `@trivia` rules: a full multi-line `ws` (declared first) and a horizontal-only `hws <- ([ \t] / blockComment)*` for intra-line gaps — and pass `@pratt(hws)` if expressions should not cross line breaks.
- **Use `@trivia` + `@semantic(comment)`, not `@token`:** Both `@token` and `@trivia` set `RuleRole`, so combining them lets the last one win. Marking comments `@trivia` keeps them distinguishable from syntax tokens when walking the CST.
- **Skipping trivia in CST walkers and `parse.action`:** Flat trivia leaves have `NodeKind.trivia`, while composite trivia containers (such as a `ws` node holding a `lineComment`) keep `NodeKind.rule` with `RuleRole.trivia` on their rule. Check both when skipping all trivia:

```d
foreach (child; parse.cst.childrenOf(store, entity)) {
	immutable childNode = parse.cst.syntaxNodeOf(store, child);
	if (childNode.kind == parse.cst.NodeKind.trivia) continue;
	if (childNode.ruleId < fp.dynarray.size(compiled.rules) && compiled.rules[childNode.ruleId].role == parse.grammar.RuleRole.trivia)
		continue;
	// Process meaningful syntax or token child here.
}
```

### Built-In O(1) Unicode Character Classes (`\p{...}` / `\P{...}`)

Instead of pasting hundreds of explicit Unicode codepoint ranges into your `.peg` file, use built-in `\p{Name}` (match) and `\P{Name}` (negated) properties — either standalone or combined inside `[...]`:

```peg
@token
@semantic(identifier)
ident <- [\p{XID_Start}_] [\p{XID_Continue}]*

@trivia
ws <- (\p{White_Space} / lineComment / blockComment)*
```

Backings live in `fp.string.unicode` (Unicode 16.0.0): ASCII bytes (`< 0x80`) execute in a single precomputed bit test inside `CharClassSpan.asciiBits`, non-ASCII codepoints use a 20 KB L1-resident O(1) 3-stage bit-trie, and loops like `[\p{XID_Continue}]*` fuse into a single `matchCharClassStar` instruction. Supported property names (matched case-, underscore-, and hyphen-insensitively):

| Property | Aliases | Matches |
| --- | --- | --- |
| `XID_Start` | `XIDS` | Unicode UAX #31 identifier start characters (add `_` via `[\p{XID_Start}_]`) |
| `XID_Continue` | `XIDC` | Unicode UAX #31 identifier continuation characters (includes `_`, digits, combining marks) |
| `White_Space` | `WSpace`, `Whitespace`, `Space` | All 25 Unicode horizontal and vertical whitespace codepoints |
| `Blank` | — | Horizontal whitespace (`\t` and General Category `Zs`) |
| `L`, `Lu`, `Ll` | `Letter`, `Upper`, `Lower` | Letters, uppercase letters, lowercase letters |
| `N`, `Nd` | `Number`, `Digit`, `Decimal_Number` | Numbers, decimal digits |
| `P`, `S`, `M`, `Z`, `C` | `Punct`, `Symbol`, `Mark`, `Separator`, `Other` | Major Unicode General Categories |
| `Hex_Digit`, `ASCII_Hex_Digit` | `XDigit`, `AHex` | Unicode (ASCII + fullwidth) or ASCII-only hex digits |

---

## 4. Static Grammar Checks and Predictive Dispatch

`parse.grammar.compileGrammar` analyzes your grammar before emitting bytecode and records diagnostics in `compiled.warnings`:

- **`WarningKind.leftRecursion` (fatal):** PEG cannot execute direct or indirect left-recursive rules (`expr <- expr '+' term`).
  Use repetition (`term ('+' term)*`) or built-in Pratt expressions (Section 7).
- **`WarningKind.undefinedRule` (fatal):** A rule was referenced without a definition.
- **`WarningKind.prefixShadowing` (warning):** A shorter literal alternative appears before a longer one sharing the same prefix (`'=' / '=='`).
- **`WarningKind.unreachableAlternative` (warning):** A nullable alternative (`a? / b`) shadows every choice after it.
- **`WarningKind.uncommittedKeyword` (warning):** A multi-term choice alternative begins with a keyword literal (`'return' expr ';'`) without a cut (`^`), meaning a syntax error after the keyword will silently backtrack instead of reporting a local error.
- **Automatic O(1) Predictive Dispatch:** Whenever all alternatives of a choice have non-nullable, pairwise disjoint `FIRST` lead-byte sets, the compiler emits `OpCode.predict` with a 256-entry jump table instead of a speculative `choice` chain.

---

## 5. Committed PEG: Cut (`^`), Labeled Failures, and Recovery

In plain PEG, a syntax error halfway through a statement causes the entire statement alternative to fail and backtrack, losing the partial tree and often reporting the error far from the real mistake.

`libparse` adds explicit commit points and recovery operators directly to `.peg` syntax:

```peg
program <- ws statement* !.

@top
statement <- letStmt / returnStmt

# Once 'let' matches, `^missing_let_semi` commits this branch:
# failures will NOT silently backtrack to `returnStmt`.
letStmt <- 'let' !identContinue ^missing_let_semi ws ident ws '=' ws number ws ';'~missing_let_semi('') ws

returnStmt <- 'return' !identContinue ^bad_return ws number ws ';' ws

@token
ident <- [a-zA-Z_][a-zA-Z0-9_]*
identContinue <- [a-zA-Z0-9_]
@token
number <- [0-9]+
@trivia
ws <- [ \t\r\n]*
```

How recovery executes when a committed rule fails:

1. **Scope of `^`:** Cut prevents backtracking out of the enclosing choice branch or committed rule, while inner `*`, `?`, `+`, `!`, and `&` loops inside that rule still terminate normally.
2. **Tier-2 Error Productions (if any `FixitTable` is attached):** Tried first on committed failures, with zero runtime cost on valid code.
3. **Bounded 1–2 Token Automatic Typo Repair (zero-example fallback):** Before panicking, the VM probes whether inserting a single missing literal (emitting a `NodeKind.missing` node), substituting a 1–2 edit typo (`retrun` -> `return`), or deleting one extra token lets the continuation advance cleanly.
   If so, it emits a structured diagnostic with a ready-to-apply `TextEdit` quick-fix and keeps parsing!
4. **Explicit Recovery (`expr~label(recoveryExpr)`):** Catches labeled or committed failures while keeping all already-parsed sibling CST nodes of the parent rule intact.
5. **`FOLLOW` Sync Panic Recovery:** If nothing else matches, the VM wraps unexpected bytes in a `NodeKind.error` node up to the rule's precomputed `FOLLOW` set (or closing delimiter `}`, `)`, `]`, `;`, `\n`), closes the partial parent rule with `NodeFlag.hasError | NodeFlag.recovered`, and continues parsing subsequent statements.

Even on arbitrarily broken input, the ECRS CST covers 100% of the source bytes verbatim.

---

## 6. Extending an Existing Grammar

Calling `parse.peg.parsePegInto` multiple times on the same `Grammar` merges new rules, `@extend(...)` Pratt operators, and `@fixit` blocks, and lets later files reuse or override rules from earlier ones (an overlay `.peg` file may even contain only `@fixit` blocks and zero rules).
This is how `doir_plus.peg` extends `doir.peg`:

```d
parse.grammar.Grammar grammar;
scope(exit) parse.grammar.free(grammar);

auto baseLoaded = parse.peg.parsePegInto(grammar, doirPegText);
scope(exit) parse.peg.free(baseLoaded);
assert(baseLoaded.ok);

auto plusLoaded = parse.peg.parsePegInto(grammar, doirPlusPegText);
scope(exit) parse.peg.free(plusLoaded);
assert(plusLoaded.ok);

parse.grammar.setStartRule(grammar, parse.grammar.findRule(grammar, "plus_program"));
```

---

## 7. Built-In Pratt Precedence Climbing (`@pratt` and `@extend`)

Instead of hand-writing ten cascading precedence rules (`addExpr`, `mulExpr`, `unaryExpr`, ...), declare a Pratt expression table directly in `.peg` with `@pratt`.
Tiers run **tightest-first** (highest precedence at the top, right under the primary atom) separated by `--` or named `-- tierName:`:

```peg
prog <- ws expr ws !.

@pratt                           # auto-inherits the grammar's @trivia rule (or @pratt(ws) / @pratt(none))
expr <- primary
  -- postfix:
  @action(evalCall)
  | postfix  call       <- call_suffix
  -- power:
  @action(evalPow)
  | right    pow        <- '^'
  -- unary:
  @action(evalNeg)
  | prefix   neg        <- '-'
  | prefix   logicalNot <- 'not'          # alphabetic literals auto-enable word boundaries
  -- multiplicative:
  @action(evalMul)
  | left     mul        <- '*'
  | left     div        <- '/'
  -- additive:
  @action(evalAdd)
  | left     add        <- '+'
  | left     sub        <- '-'
  -- comparison:
  | nonassoc eq         <- '=='           # rejects unparenthesized chaining like `a == b == c`
  | nonassoc lt         <- '<'
  -- assign:
  | right    assign     <- '='
  | right    addAssign  <- '+='           # longest literal matches first (`+=` beats `+`)

primary <- '(' ws expr ws ')' / number / ident
call_suffix <- '(' ws (expr (ws ',' ws expr)*)? ws ')'
@token
@semantic(number)
number <- [0-9]+
@token
@semantic(identifier)
ident <- [a-zA-Z_][a-zA-Z0-9_]*
@trivia
ws <- [ \t]*
```

Every `| fixity name <- pattern` arm creates a real rule (`name`) in the grammar and wraps its ECRS CST node with that `RuleId` — so `@action(...)`, `@semantic(...)`, and trailing `{ ... }` inline action blocks work on Pratt arms identically to normal rules.

### Extending a `@pratt` Rule from Another `.peg` File

An extension `.peg` file (loaded into the same `Grammar` with a second `parsePegInto` call) can inject new operators at any relative point in the precedence ladder using `@extend(targetRule, fixity, anchor)`:

```peg
@extend(expr, postfix, top)                    # tightest tier (above everything)
bang <- '!'

@extend(expr, left, below: multiplicative)     # inserts a new tier between `multiplicative` and `additive`
pipe <- '|>'

@extend(expr, left, above: pipe)               # anchors against another operator rule name
backtickOp <- '`' ws ident ws '`'

@extend(expr, left, same: additive)            # joins an existing tier
concat <- '++'

@extend(expr, right, bottom)                   # loosest tier (below everything)
seqAssign <- ':='
```

- Supported fixities: `prefix`, `postfix`, `left`, `right`, `nonassoc`.
- Alphabetic literal operators (like `'not'`, `'and'`, `'or'`, `'in'`) automatically enforce `WordBoundaryMode.requireBoundary` so `nothing` is never split into `not` + `hing`.
- Longer literal operators automatically match before shorter prefixes (so `+=` and `==` are never split by `+` or `=`, even across precedence tiers).
- All trivia between operands and operators is recorded verbatim in the ECRS CST.
- You can still construct low-level Pratt tables programmatically in D via `parse.grammar.addPrattSpec`, `addPrattOperator`, `addPrattExprOperator`, `addPrattTier`, and `addPrattRuleLiteralOp`.

---

## 8. Context-Sensitive Tokens via Lexical Hooks

Some tokens cannot be expressed in pure context-free PEG — for example, DOIR's multi-quote raw strings (`"""..."""`, `""""...""""`, closed by the exact run of quotes that opened them) or Python-style indentation.

Write a pure `@nogc nothrow` callback matching `parse.grammar.LexicalHookFn`, register it, and bind any rule name to it:

```d
parse.grammar.LexicalMatch matchMyToken(const(char)[] source, size_t offset, void* userData) @nogc nothrow {
	cast(void) userData;
	// Return LexicalMatch(endOffset, tokenKind, true) on match, or LexicalMatch.init on mismatch.
	return parse.grammar.matchMultiQuoteRawString(source, offset, null);
}

immutable hookId = parse.grammar.registerLexicalHook(grammar, "raw_string", &matchMyToken);
assert(parse.grammar.bindRuleToHook(grammar, "RawString", hookId));
```

`parse.grammar.matchMultiQuoteRawString` is built into `libparse` and can be bound directly without writing a wrapper.

---

## 9. Example-Based `bad` -> `good` Diagnostics and Self-Verified Fix-Its (`@fixit`)

Instead of hand-coding fragile error-message heuristics in host code, declare concrete `bad` -> `good` examples directly inside your `.peg` file with `@fixit` blocks (placed right beside the rules they diagnose, grouped at the bottom of the file, or loaded from a separate fix-its-only `.peg` overlay):

- **Tier 1 (Failure Fingerprints):** Plain `bad` / `good` strings with no metavariables.
  At build time, `compileFixits` runs the base grammar on `bad`, indexes `(ruleStackSuffix, expected, unexpected)`, and computes the minimal `TextEdit` diff to `good`.
- **Tier 2 (Failure-Only Error Productions):** Patterns with typed metavariables `$name:RuleName`.
  At build time, `compileFixits` compiles `bad` into the unreachable failure-only tail of `CompiledGrammar.code` (zero cost on valid code).
  On failure, each `$name:RuleName` is parsed by the real grammar rule, preserving its CST subtree and splicing the exact original bytes (including inner comments and formatting!) into `good`.

```peg
# Tier 2: structural rewrite with typed metavariables (auto-selected because `bad` uses `$var:Rule`).
@fixit(D003) {
	bad:     "fn $name:Identifier($params:ParameterList) -> $ret:Type $body:Block"
	good:    "$name : ($params) -> $ret = $body"
	message: "functions are declarations: `name : (params) -> Return = { ... }`"
	title:   "Rewrite as declaration"
	sample:  name = "add", params = "a: i32", ret = "i32", body = "{ x : i32 = 1; }"
}

# Tier 1: failure fingerprint for an unclosed call (auto-selected when `bad` has no `$var`, or explicit via `tier: fingerprint`).
@fixit(D004) {
	tier:    fingerprint
	bad:     "foo("
	good:    "foo()"
	message: "unclosed function call; expected `)`"
	title:   "Insert `)`"
}
```

`@fixit` block reference:

- **Header code (optional):** `@fixit(D003) { ... }` or `@fixit("DOIR-003") { ... }` (or set `code: "D003"` inside the block; omit both if no diagnostic code is needed).
- **Required fields:** `bad: "..."` (non-empty pattern), `good: "..."` (replacement template; may be `""` for deletion fixes), and `message: "..."` (non-empty diagnostic headline). Both `'...'` and `"..."` strings with standard escapes (`\n`, `\t`, `\'`, `\"`, `\\`, `\xHH`, `\uHHHH`) are supported.
- **Optional fields:**
  - `title: "..."` — quick-fix menu label (defaults to `message` when omitted).
  - `sample: name = "add", ret = "i32"` — concrete bindings for `$var:RuleName` metavariables used by build-time self-verification (can be comma-separated on one line or split across repeated `sample:` lines; not needed for Tier-1 examples).
  - `tier: auto | automatic | fingerprint | errorProduction` — overrides automatic tier selection (defaults to `automatic`: Tier 2 when `bad` contains `$var`, Tier 1 otherwise).
- **Formatting:** Commas or semicolons between fields are optional, and `#` comments work anywhere inside the block. See `tests/fixtures/peg.peg` for `libparse` dogfooding `@fixit(PEG001)` on its own `.peg` grammar (`$name:Ident = $body:Choice` -> `$name <- $body`).

Every `@fixit` parsed by `parse.peg.parsePegInto` lands directly in `grammar.fixits`, so compiling, self-verifying, and parsing from D takes just a few lines:

```d
// Compile all `@fixit` blocks loaded from `.peg` into `grammar.fixits`.
auto table = parse.fixit.compileFixits(compiled, grammar.fixits);
scope(exit) parse.fixit.free(table);
assert(table.ok);

// Build-time self-verification: proves every `bad` fails the base grammar,
// triggers its fix-it, rewrites to `good`, `good` parses cleanly, and no two collide.
auto report = parse.fixit.verifyFixits(compiled, grammar.fixits, table);
scope(exit) parse.fixit.free(report);
assert(report.ok);

// Parse with fix-its active and render Ariadne diagnostics through libdiagnose.
auto broken = parse.fixit.parseWithFixits(compiled, table, "fn f(x: i32) -> i32 { /* keep */ y : i32 = 1; }");
scope(exit) parse.vm.free(broken);
auto rendered = parse.editor.renderDiagnostics("demo.doir", broken.tree.store, broken.tree.root);
scope(exit) fp.string.free(rendered.get);
```

In the C API (`include/libparse.h`), `parse_grammar_load_peg` populates the same `Grammar.fixits` automatically, so `parse_grammar_compile` and `parse_compiled_verify_fixits` pick up `.peg` `@fixit` blocks with zero extra calls.
If you ever need to synthesize additional fix-its dynamically from host code (or augment an unmodified third-party `.peg` file), you can still append to `grammar.fixits` (or a standalone `parse.fixit.FixitSet`) via `parse.fixit.addExample` and `parse.fixit.addSampleBinding` (or `parse_grammar_add_fixit` in C).

---

## 10. ECRS Storage and Incremental Reparsing

Every parsed document lives inside an `ecrs.context.Context` (`parsed.tree.store`, or your own `Context` via `parse.vm.parseInto`):

- Structural CST nodes are `ecrs.registry.EntityId` entities carrying `SyntaxNode` (with `startByte`, `byteLength`, `firstToken`, and `tokenCount` folded inline), `Children`, and `Parent` components (`parse.cst.CstView` works directly with every `fp.tree` algorithm and `ecrs.datalog`).
- In the default `CstStorageMode.compact` mode, leaf tokens and trivia live in a contiguous `DocumentTokens` (`TokenEntry[]`) ECRS component on the document root, while `@token` rules carrying `@action(...)` are still materialized as ECRS entities so actions attach directly to them. Query leaves via `parse.cst.documentTokensOf`, `parse.cst.tokensOf`, `parse.cst.tokenTextOf`, `parse.cst.tokenAtOffset`, and `parse.cst.findDirectTokenByRule`, or opt into `CstStorageMode.expanded` via `ParseOptions.storageMode` when every leaf must be an ECRS entity.
- The verbatim source lives in `DocumentSource` on the root entity.
- Diagnostics and quick-fixes live as entities linked from `DocumentDiagnostics` with `DiagnosticInfo` and `DiagnosticTarget`.

When you edit inside a balanced `@braces` / `@parens` / `@brackets` block or `@top` item, `parse.vm.parseIncremental` reparses only that subtree and splices it in place:

```d
parse.vm.IncrementalStats stats;
immutable updated = parse.vm.parseIncremental(
	compiled,
	parsed.tree.store,
	parsed.tree.root,
	parse.cst.SourceEdit(editStart, editOldEnd, "42"),
	stats,
);
assert(updated.ok);
assert(!stats.fellBackToFull);
assert(stats.reusedNodes > 0);
```

Every untouched CST entity keeps its exact `EntityId` and any custom compiler or IDE components attached to it survive the edit intact.

---

## 11. Semantic Actions (`@action(name)` and Inline `{ ... }` Blocks)

Because PEG parsers backtrack, `libparse` never runs side-effecting callbacks mid-parse.
Instead, `parse.action` walks the committed ECRS CST (bottom-up post-order by default, like yacc, or top-down pre-order) and dispatches rule actions in O(1) time via a `RuleId`-indexed `BoundActions` table.
Actions write their results directly as components in the shared `ecrs.context.Context` rather than pushing onto a separate value stack.

### Named Actions (Zero Code Generation)

Tag rules with `@action(name)` in `.peg`:

```peg
@action(calc.sum)
expr <- term ('+' term)* !.

@action(calc.product)
term <- number ('*' number)*

@token
@semantic(number)
@action(calc.number)
number <- [0-9]+
```

Then register D callbacks (or C callbacks via `parse_actions_register`) in a `parse.action.ActionRegistry` and run them over the parsed ECRS CST:

```d
struct CalcValue {
	long value = 0;
}

static parse.action.ActionStatus evalNumber(ref ecrs.context.Context store, ref const parse.action.ActionContext context) @nogc nothrow {
	long parsed = 0;
	foreach (byteValue; context.text)
		parsed = parsed * 10 + (byteValue - '0');
	return ecrs.context.setComponent!CalcValue(store, context.entity, CalcValue(parsed))
		? parse.action.ActionStatus.ok
		: parse.action.ActionStatus.abort;
}

static parse.action.ActionStatus evalSum(ref ecrs.context.Context store, ref const parse.action.ActionContext context) @nogc nothrow {
	long total = 0;
	foreach (child; parse.cst.childrenOf(store, context.entity)) {
		const childValue = ecrs.context.findComponent!CalcValue(store, child);
		if (childValue !is null) total += childValue.value;
	}
	return ecrs.context.setComponent!CalcValue(store, context.entity, CalcValue(total))
		? parse.action.ActionStatus.ok
		: parse.action.ActionStatus.abort;
}

parse.action.ActionRegistry registry;
scope(exit) parse.action.free(registry);
parse.action.registerAction(registry, "calc.number", &evalNumber);
parse.action.registerAction(registry, "calc.product", &evalProduct);
parse.action.registerAction(registry, "calc.sum", &evalSum);

auto bound = parse.action.bindActions(registry, compiled);
scope(exit) parse.action.free(bound);
assert(bound.ok); // catches typos or unregistered `@action(...)` names up front

immutable run = parse.action.runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root);
assert(run.ok);
```

For unmodified third-party `.peg` files without `@action` annotations, use `parse.action.registerRuleAction(registry, "ruleName", &handler)`.
After an incremental reparse, pass the replaced `anchorEntity` as `startEntity` to `runBoundActions` to re-reduce only the changed subtree.

### Inline `{ ... }` Action Blocks (For External Runtimes / JITs)

A rule may also end with a verbatim balanced `{ ... }` action block (optionally tagged with `@action(dialect)`):

```peg
@token
@action(doir)
number <- [0-9]+ {
	parse_int(text)
}
```

`libparse` does not interpret or compile the block itself — it preserves the inner text verbatim on `CompiledRule.actionSource` (handling nested `{ ... }`, `//` / `/* */` comments, and quoted strings cleanly).
An upper runtime (such as a JIT compiler or embedded script engine) hooks in without modifying `libparse` in either of two ways:

- **Compile once at bind time:** `parse.action.setInlineCompiler(registry, &compileBlock, &releaseHandle, compilerData)` compiles each inline block once during `bindActions`, returning a native `ActionHandlerFn` trampoline + opaque handle released cleanly by `parse.action.free(bound)`.
- **Interpret dynamically:** `parse.action.setInlineHandler(registry, &interpretBlock, runtimeData)` receives `context.actionSource` and `context.actionName` directly on each matching CST node.

### Generating Typed CST & Action Bindings (`parse.codegen`)

To eliminate stringly-typed rule lookups (`findCompiledRule`) and action names in D frontends while keeping runtime `parse.vm` and ECRS storage, generate a typed binding module from your `.peg` file(s):

```sh
dub run --config=codegen --compiler=ldc2 -- --module=calc.cst -o source/calc/cst.d calc.peg
```

Or programmatically via `parse.codegen.generateDBindings(grammar, parse.codegen.CodegenOptions("calc.cst"))`.
The generated `-betterC` module provides:
- `enum RuleId` + `verifyCompiledLayout(compiled)` to catch `.peg` / binding drift immediately at startup.
- Typed CST wrapper structs (`ProgNode`, `ExprNode`, `AddNode`, ...), downcasts (`asProg`), direct child accessors (`exprOf`, `exprCountOf`), and Pratt operand helpers (`leftOperandOf`, `rightOperandOf`, `operandOf`).
- A compile-time checked `ActionHandlers` struct + `registerActionHandlers(registry, handlers)` covering every `@action(name)` in the grammar.

---

## 12. Optional Demand-Driven Incremental Queries (`parse.query`)

`libparse`'s core modules (`parse.grammar`, `parse.cst`, `parse.vm`, `parse.editor`, etc.) never import `ecrs.query`, so batch parsers and embedded frontends stay completely free of query-engine overhead.
When building an IDE, LSP server, or multi-document analyzer that wants Salsa-style memoization, early cutoff, and parallel batching directly over `libparse` CSTs, opt in by importing `parse.query`:

```d
static import ecrs.context;
static import parse.cst;
static import parse.query;
static import parse.vm;

auto store = ecrs.context.create();
scope(exit) ecrs.context.free(store);
auto engine = parse.query.create(store, compiled);
scope(exit) parse.query.free(engine);

immutable doc = parse.query.addDocument(engine, "fn alpha {\n  one\n}\nfn beta {\n  two\n}\n");
const symbols = parse.query.documentSymbols(engine, doc);
const folds = parse.query.foldingRanges(engine, doc);

// Incremental edits reuse untouched sibling CST entities and their memos automatically.
parse.vm.IncrementalStats stats;
immutable edited = parse.query.setDocumentText(engine, doc, "fn alpha {\n  six\n}\nfn beta {\n  two\n}\n", stats);
assert(edited.ok);
assert(!stats.fellBackToFull);
```

Because `parse.query.ParseEngine` embeds `ecrs.query.QueryEngine` at offset 0:
- Built-in queries (`DocumentRootQuery`, `SemanticTokensQuery`, `FoldingRangesQuery`, `DocumentSymbolsQuery`, `DocumentDiagnosticsQuery`) memoize in ECRS with early-cutoff equality checks and automatic entity remapping across `parse.query.compact`.
- Custom per-subtree queries accepting `ref parse.query.ParseEngine` run directly through `parse.query.query!MyQuery(engine, key)` and `parse.query.demandEach!MyQuery(engine, keys)`: untouched sibling subtrees preserve their `EntityId`s and skip recomputation even when earlier edits shift byte offsets.

---

## 13. `.peg` Syntax Cheat Sheet

| Syntax | Meaning |
| --- | --- |
| `# comment` | Comment to end of line |
| `Rule <- expr` | Rule definition |
| `A / B` | Ordered choice (try `A`, then `B`) |
| `A B` | Sequence |
| `e*`, `e+`, `e?` | Zero-or-more, one-or-more, optional |
| `&e`, `!e` | Positive / negative zero-width lookahead |
| `!.` | End of input |
| `.` | Any single UTF-8 codepoint |
| `'abc'`, `"abc"` | Exact literal with escapes (`\n`, `\t`, `\xHH`, `\uHHHH`, `\UHHHHHHHH`, `\\`, `\'`, `\"`) |
| `[a-z0-9]`, `[^"\n]`, `\p{XID_Start}`, `\P{White_Space}` | Positive/negated character class or O(1) built-in Unicode property (also combinable inside `[...]`) |
| `( expr )` | Grouping |
| `^`, `^label` | Cut / commit (anonymous or labeled) |
| `e~label(rec)`, `e~label` | Labeled recovery handler (`rec` defaults to epsilon) |
| `@token`, `@trivia`, `@inline`, `@top`, `@symbol`, `@fold`, `@braces`, `@parens`, `@brackets`, `@semantic(kind)`, `@action(name)` | Rule metadata, inlining, semantic token, and named action annotations |
| `@pratt`, `@pratt(ws)`, `@pratt(none)` | Built-in Pratt expression rule with tightest-first `--` / `-- name:` tiers and `\| fixity name <- pattern` arms |
| `@extend(expr, fixity, anchor)` | Cross-file Pratt extension (`top`, `bottom`, `same: target`, `above: target`, `below: target`) |
| `@fixit(code) { bad: "..." good: "..." message: "..." ... }` | Top-level declarative `bad` -> `good` fix-it block (`bad`, `good`, `message`, optional `title`, `code`, `tier`, repeatable `sample: k = "..."`) |
| `Rule <- expr { ... }` | Verbatim trailing inline action block (for external runtimes / JIT compilers) |
