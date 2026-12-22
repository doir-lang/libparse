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

@skipped
ws <- ([ \t\r\n] / lineComment)*
@skipped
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
| `@skipped` | Marks whitespace/comment rules as `NodeKind.trivia`. If a `@skipped` rule contains nested sub-rules (such as `lineComment` or `blockComment` inside `ws`), those comment nodes stay distinct so semantic tokens and folding ranges see them while raw whitespace runs collapse into single trivia leaves. |
| `@inline` | Marks a transparent factoring or lexical helper rule that emits no CST wrapper node (its children attach directly to the caller's node, and pure leaf helpers are bytecode-inlined at compile time). |
| `@top` | Marks a direct top-level item under the start rule as an incremental reparsing anchor and outline item. |
| `@symbol` | Surfaces the rule in `parse.editor.collectDocumentSymbols` (its display name and selection span come from its first `SemanticKind.identifier` descendant). |
| `@fold` | Surfaces multi-line instances of the rule in `parse.editor.collectFoldingRanges`. |
| `@braces`, `@parens`, `@brackets` | Marks balanced `{ ... }`, `( ... )`, or `[ ... ]` containers. Enables both folding ranges and O(edited block) incremental reparsing via `parse.vm.parseIncremental`. |
| `@semantic(kind)` | Sets the rule's `SemanticKind` for `parse.editor.collectSemanticTokens` directly in `.peg` text (`none`, `keyword`, `identifier`, `type`, `function`, `number`, `string`, `comment`, `operator`, `punctuation`, `parameter`, `variable`). |
| `@action(name)` | Attaches a named semantic action hook resolved at runtime through `parse.action.ActionRegistry` (supports dotted names like `@action(calc.sum)`), or tags the dialect/runtime of a trailing inline `{ ... }` action block. |
| `@pratt`, `@pratt(ws)`, `@pratt(none)` | Turns a rule into a built-in Pratt precedence-climbing expression with tightest-first `--` tiers and `\| fixity name <- pattern` arms (`@pratt` defaults to the grammar's `@skipped` rule). |
| `@extend(expr, fixity, anchor)` | Injects a rule as an operator into an existing `@pratt` rule from anywhere (including another `.peg` file), anchored by `top`, `bottom`, `same: target`, `above: target`, or `below: target`. |
| `@skip`, `@skip(ws)`, `@skip(none)` | Enables or disables automatic whitespace skipping between sequence terms inside a single rule (bare `@skip` uses the active `@default_skip` or first `@skipped` rule; `@skip(none)` opts a rule out of `@default_skip(ws)`). |
| `@expect("label")` | Supplies a human-readable expected description for syntax diagnostics whenever the rule fails (for example `@expect("an identifier")`). |
| `@keyword` | Registers the rule's literal(s) in the `<reserved>` keyword set, enforces a `@word(...)` boundary automatically, and implies `@semantic(keyword)` unless the rule has its own `@semantic(...)`. |
| `@align`, `@indent` | Opens a backtrackable column-layout scope on rule entry (`@align` records the current column; `@indent` requires column strictly greater than the enclosing indent) and automatically emits `FoldingKind.block` folding ranges in `parse.editor`. |
| `@with(flag)`, `@without(flag)` | Enables or disables a named scoped mode flag for the duration of the rule, queried via `<if(flag)>` and `<unless(flag)>` (useful for suspending indentation inside `( ... )` or `[ ... ]`). |
| `@hook(name)` | Binds the rule to a registered `LexicalHookFn` or backtrack-safe `ContextHookFn` validated at `compileGrammar` time. |
| `@word(rule)`, `@default_skip(rule)`, `@indent_policy(...)` | Top-level directives setting the word-boundary continuation rule for `` `kw` `` / `@keyword` / `<reserved>`, the default auto-skip trivia rule, and tab-width/policy (`tabs: spaces\|tabstop\|reject, width: N`). |
| `@fixit(code) { ... }` | Top-level declarative `bad` -> `good` diagnostic and quick-fix block stored directly in `Grammar.fixits` (see Section 9). |

You can also override semantic kinds dynamically from D (for example, when loading an unmodified third-party `.peg` file without `@semantic` annotations):

```d
parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.SemanticKind.identifier);
```

---

## 3. Trivia (Whitespace and Comments)

Unlike a traditional lexer that discards spaces and comments before parsing, `libparse` builds a **lossless** ECRS CST where every source byte — whitespace, newlines, line comments, and block comments — is preserved verbatim so `parse.cst.printLossless` round-trips identically and fix-its or incremental edits never destroy user formatting.

`@skipped` tells `libparse` which rules represent whitespace and comments rather than meaningful syntax.

### Explicit vs. Automatic Trivia (`@skip` and `@default_skip`)

- **Unannotated rules keep trivia explicit:** Marking `ws` with `@skipped` tells `libparse` how to classify `ws` in the CST, not where to insert it.
  Unannotated rules stay raw PEG so you retain full control where whitespace is forbidden (inside tokens, string interpolations, or significant-newline rules).
- **Per-rule `@skip` / `@skip(ws)`:** Annotating a rule, template, or Pratt arm with `@skip` (uses `@default_skip` or the first `@skipped` rule) or `@skip(ws)` automatically inserts `ws` between sequence terms and between iterations of `*`, `+`, and `{m,n}`.
- **Grammar-wide `@default_skip(ws)`:** Declaring `@default_skip(ws)` at the top of a `.peg` file turns on automatic skipping for every syntax rule (and template and overlay loaded into the same `Grammar`), while automatically leaving `@token` and `@skipped` rules raw.
  Opt any individual syntax rule out with `@skip(none)`.
- **Leading and trailing trivia:** Automatic skipping inserts `ws` *between* terms of a rule, not before the very first token of the file, so start your entry rule with `ws` (for example `program <- ws stmt* !.`).
- **In `@pratt` rules, trivia is automatic:** `@pratt` (with no argument) automatically skips the grammar's default trivia rule around every prefix, infix, postfix, and ternary operator.
  The **first** `@skipped` rule declared in `.peg` becomes that grammar-wide default (`Grammar.triviaRule`), so always declare your top-level `ws` rule **before** helper comment rules (or override per rule with `@pratt(myWs)` / `@pratt(none)`, or in D via `parse.grammar.setTriviaRule`).

```peg
@default_skip(ws)

# `ws` is inserted automatically between `ident`, `'='`, `number`, and `';'`,
# and between iterations of `stmt*`. Leading `ws` handles whitespace at file start.
program <- ws stmt* !.
stmt    <- 'let' ident '=' number ';'

# Opt out of `@default_skip(ws)` on a rule where spaces must NOT appear between parts.
@skip(none)
versionTag <- 'v' [0-9]+ '.' [0-9]+

# `@token` and `@skipped` rules never auto-skip, even under `@default_skip(ws)`.
@token
ident  <- [a-zA-Z_][a-zA-Z0-9_]*
@token
number <- [0-9]+
@skipped
ws     <- [ \t\r\n]*
```

### Recommended Pattern: Composite `ws` + Comment Sub-Rules

```peg
# Declare the top-level trivia rule FIRST so `@pratt` inherits `ws` automatically.
@skipped
ws <- ([ \t\r\n] / lineComment / blockComment)*

@skipped
@semantic(comment)
lineComment <- '//' (![\r\n] .)*

@skipped
@semantic(comment)
blockComment <- '/*' (!'*/' .)* '*/'
```

Here is what `parse.vm` emits in the ECRS CST for `@skipped` rules:

1. **Zero-byte match (`ws` matches nothing):** Emits **no CST entity at all**, so placing `ws` generously in your grammar never bloats the ECRS store with empty nodes.
2. **Flat trivia match (raw characters only, no nested rules — e.g. `"   \n  "`):** Collapses the entire run into a single `NodeKind.trivia` leaf with `NodeFlag.hasTrivia`, instead of emitting one leaf per byte.
3. **Composite trivia match (nested comment sub-rules — e.g. `"  // note\n  "`):** Keeps `ws` as an internal container holding a collapsed `NodeKind.trivia` leaf for `"  "`, a distinct `lineComment` `NodeKind.trivia` leaf for `"// note"`, and a collapsed `NodeKind.trivia` leaf for `"\n  "`.

Because comment sub-rules stay distinct inside `ws`:
- `parse.editor.collectSemanticTokens` highlights `lineComment` and `blockComment` as `SemanticKind.comment` without highlighting plain spaces.
- `parse.editor.collectFoldingRanges` automatically turns multi-line `blockComment` spans into `FoldingKind.comment` folding ranges.
- `parse.cst.printLossless` still reprints every byte in order.

### Common Idioms & Pitfalls

- **Trailing-trivia convention:** Consume leading `ws` once at the start of your entry rule (`program <- ws item* !.`), then have every token/punctuation rule consume trailing `ws` (see `Spacing` in `tests/fixtures/peg.peg`). That avoids accidental `ws ws` gaps and keeps syntax rules clean.
- **Significant newlines:** If newlines terminate statements (like `Terminator` in `tests/fixtures/doir.peg`), define two `@skipped` rules: a full multi-line `ws` (declared first) and a horizontal-only `hws <- ([ \t] / blockComment)*` for intra-line gaps — and pass `@pratt(hws)` if expressions should not cross line breaks.
- **Use `@skipped` + `@semantic(comment)`, not `@token`:** Both `@token` and `@skipped` set `RuleRole`, so combining them lets the last one win. Marking comments `@skipped` keeps them distinguishable from syntax tokens when walking the CST.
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

@skipped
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
- **`WarningKind.undefinedHook` (fatal):** A `@hook(name)` or `<hook(name)>` referenced a hook name that was never registered with `registerLexicalHook` or `registerContextHook`.
- **`WarningKind.unboundBackref` (warning):** A backreference (`$name` / `i$name`) references a capture slot that is never bound anywhere in the grammar.
- **`WarningKind.prefixShadowing` (warning):** A shorter literal alternative appears before a longer one sharing the same prefix (`'=' / '=='`).
- **`WarningKind.unreachableAlternative` (warning):** A nullable alternative (`a? / b`) shadows every choice after it.
- **`WarningKind.uncommittedKeyword` (warning):** A multi-term choice alternative begins with a keyword literal (`'return' expr ';'`) without a cut (`^`), meaning a syntax error after the keyword will silently backtrack instead of reporting a local error.
- **Automatic O(1) Predictive Dispatch:** Whenever all alternatives of a choice have non-nullable, pairwise disjoint `FIRST` lead-byte sets (propagated through capture slots as well), the compiler emits `OpCode.predict` with a 256-entry jump table instead of a speculative `choice` chain.

---

## 5. Committed PEG: Cut (`^`), Labeled Failures, and Recovery

### Why Plain PEG Produces Poor Errors

Consider parsing this broken two-statement input with plain PEG:

```text
let x = ;
return 42;
```

```peg
program    <- ws statement* !.
statement  <- letStmt / returnStmt
letStmt    <- 'let' ws ident ws '=' ws number ws ';' ws
returnStmt <- 'return' ws number ws ';' ws
```

Without a cut, here is what happens:

1. `letStmt` matches `let`, `x`, and `=`, then fails at `;` because `number` is missing.
2. Plain PEG treats that failure as "maybe this wasn't a `letStmt` after all" and **backtracks all the way back to `let`**, throwing away the partial `letStmt` node.
3. `statement` tries `returnStmt`, which also fails at `let`.
4. `statement*` stops with zero statements matched, `!.` fails at `let`, and `return 42;` is never even parsed.

### Adding a Cut (`^`): "We Know Which Rule We Are In"

Place `^` immediately after the token that uniquely commits the parser to that branch (usually a keyword or opening delimiter):

```peg
letStmt    <- `let` ^ ident '=' number ';'
returnStmt <- `return` ^ number ';'
```

Now trace the exact same broken input `let x = ;\nreturn 42;`:

1. `letStmt` matches `let` and crosses `^`.
   The parser is now **committed** to `letStmt`: if anything later in `letStmt` fails, it will **not** backtrack to `returnStmt` or discard the partial `letStmt`.
2. `letStmt` matches `x` and `=`, then fails right at `;` where `number` was expected.
3. `libparse` records the diagnostic **at `;`** (`expected number`), preserves the partial `letStmt` CST node (`let`, `x`, `=`), recovers past the broken statement, and continues on to parse `return 42;` cleanly.

Inner loops and lookaheads (`*`, `+`, `?`, `&`, `!`) inside a committed rule still work and terminate normally; `^` only prevents silent backtracking **out** of the committed choice branch or rule.

### Named Labels (`^label`) and Explicit Recovery (`expr~label(handler)`)

A bare `^` uses `libparse`'s built-in recovery (auto-repair or skipping to the rule's `FOLLOW` set).
When you want explicit control over **where** and **how** recovery synchronizes — for example, skipping to `;` after a bad statement, or skipping to `}` inside a block — pair a **labeled cut** (`^label`) with a **recovery handler** (`expr~label(handler)`).

Think of `^label` as **tagging a failure** (like `throw`) and `expr~label(handler)` as **catching it** at an outer boundary (like `try { expr } catch (label) { handler }`):

```peg
@word(identContinue)
@default_skip(ws)

# Wrap each statement in `~stmt_err(...)`: if a committed statement fails with
# `stmt_err`, run `<sync(';')>` to skip to (and consume) the next `;`, then keep looping.
program <- ws statement~stmt_err(<sync(';')>)* !.

@top
statement <- letStmt / returnStmt

# Once `let` or `return` matches, `^stmt_err` commits the rule and tags any
# later failure in this rule with `stmt_err`.
letStmt    <- `let` ^stmt_err ident '=' number ';'
returnStmt <- `return` ^stmt_err number ';'

@expect("an identifier")
@token
ident <- !<reserved> [a-zA-Z_][a-zA-Z0-9_]*
identContinue <- [a-zA-Z0-9_]
@token
number <- [0-9]+
@skipped
ws <- [ \t\r\n]*
```

`~label(...)` is a postfix operator on any `Primary` (a rule reference like `statement~stmt_err(...)` or a parenthesized group like `('bad' ^stmt_err("..."))~stmt_err(...)`).
Omitting the handler (`expr~label`) catches the failure and recovers with epsilon (consuming nothing).

### Custom Messages, `@expect`, and Sync Helpers

`libparse` provides four cut forms and three helpers to keep diagnostics clear and recovery concise:

- **`^`** — anonymous commit (prevents backtracking, triggers default recovery).
- **`^label`** — labeled commit (caught by an enclosing `~label(...)` handler).
- **`^"message"`** — immediate failure at this position with a custom diagnostic message.
- **`^label("message")`** — immediate labeled failure with a custom diagnostic message (also caught by `~label(...)`).
- **`@expect("an identifier")`** — replaces a rule's raw name in `expected ...` diagnostics.
- **`<until(stop)>`** — shorthand for `(!stop .)*` (skips bytes up to `stop` without consuming `stop`).
- **`<sync(stop)>`** — shorthand for `(!stop .)* stop?` (skips bytes up to and including `stop`).

### Exact Recovery Order

Whenever a committed rule fails, `parse.vm` tries recovery in order from highest precision to broadest fallback:

1. **Tier-2 Error Productions (if a `FixitTable` is attached):** Tried first on committed failures, with zero runtime cost on valid code.
2. **Bounded 1–2 Token Automatic Typo Repair (zero-example fallback):** Probes whether inserting a single missing literal (emitting a `NodeKind.missing` node), fixing a 1–2 edit typo (`retrun` -> `return`), or deleting one stray token lets the continuation succeed.
   If so, it emits a structured diagnostic with a ready-to-apply `TextEdit` quick-fix and keeps parsing.
3. **Explicit Recovery (`expr~label(handler)`):** Catches matching labeled (or anonymous) failures while keeping all already-parsed sibling CST nodes intact.
4. **`FOLLOW` Sync Panic Recovery:** Wraps unexpected bytes in a `NodeKind.error` node up to the rule's precomputed `FOLLOW` set (or closing delimiter `}`, `)`, `]`, `;`, `\n`), marks the partial parent node with `NodeFlag.hasError | NodeFlag.recovered`, and continues parsing subsequent statements.

Even on arbitrarily broken input, the ECRS CST covers 100% of the source bytes verbatim.

---

## 6. Grammar Ergonomics: Templates, Keywords, Shorthands, and Composition

All of the features in this section expand at compile time during `.peg` lowering into the same core PEG IR and bytecode — so they add zero runtime overhead compared to writing the longhand grammar by hand.

### Parameterized Template Rules

Real grammars repeat the same structural patterns over and over: comma-separated lists, parenthesized groups, recovery-wrapped statements, or indented blocks.
A **parameterized template rule** (`Name(param1, param2) <- expr`) acts as a hygienic compile-time macro: every call `Name(arg1, arg2)` expands the template body inline with each parameter replaced by the argument expression, without creating an extra CST wrapper node for the template itself.

```peg
@default_skip(ws)

sepBy(item, sep)      <- item (sep item)*
sepByTrail(item, sep) <- item (sep item)* sep?
parens(inner)         <- '(' inner ')'

# Nested calls expand cleanly: `parens` receives `sepByTrail(expr, ',')?`.
argList  <- parens(sepByTrail(expr, ',')?)   # matches `()`, `(a, b)`, `(a, b,)`
dottedId <- sepBy(ident, '.')                # matches `std`, `std.io.print`
```

Templates obey the active `@default_skip(...)` (or their own `@skip` / `@skip(ws)` / `@skip(none)` annotation).
Wrong argument counts and cyclic template recursion are rejected at `.peg` load time.

### First-Class Keywords and Word Boundaries (`@word`, `` `kw` ``, `@keyword`, `<reserved>`)

In plain PEG, every keyword needs two pieces of boilerplate: a trailing boundary guard (`'return' !IdentCont`) so `return` does not match the prefix of `returnValue`, and a manually maintained `Keywords <- ('let' / 'return' / ...) !IdentCont` rule inside `ident` so keywords cannot be parsed as identifiers.

With `@word(IdentCont)` and backtick keywords (`` `return` ``), `libparse` generates both automatically:

```peg
@word(IdentCont)
@default_skip(ws)

# Each backtick keyword expands to `'word' !IdentCont` AND registers itself in `<reserved>`.
stmt <- `let` ident '=' ident ';' / `return` ident ';'

# Use `@keyword` when you want a named keyword rule (or a choice of keywords)
# to enforce `!IdentCont` and register its literals in `<reserved>` too.
@keyword
extra_kw <- 'yield'

# `!<reserved>` compiles to a single ASCII-indexed `OpCode.notKeywordSet` check
# covering every backtick keyword and `@keyword` literal in the grammar.
@token
ident <- !<reserved> [a-zA-Z_][a-zA-Z0-9_]*

@token
IdentCont <- [a-zA-Z0-9_]
```

On `"let return_val = yield;"`:
- `` `let` `` matches `let` (followed by space, not `IdentCont`).
- `ident` accepts `return_val` (`return` is followed by `_`, which IS in `IdentCont`, so `<reserved>` does not reject it).
- `ident` rejects `yield` because `@keyword` registered `"yield"` in `<reserved>`.

Backtick keywords are also highlighted: each one is its own CST leaf with the reserved token kind `parse.grammar.keywordToken`, which `parse.editor.collectSemanticTokens` reports as `SemanticKind.keyword`.
Inside a rule that has its own `@semantic(...)` kind, that kind covers the keyword instead.

`@keyword` likewise implies `@semantic(keyword)`, so the rule is highlighted as a keyword without a second annotation.
An explicit `@semantic(...)` on the same rule wins in either order, and `@semantic(none)` turns the highlighting off.

You can also use `<reserved>` positively (without `!`) when a grammar needs to match any reserved word explicitly.
If `@word(...)` is omitted, the word-continuation class defaults to `[A-Za-z0-9_]`.

### Bounded Repetition (`{n}`, `{m,}`, `{m,n}`)

Use `{n}` for an exact count, `{m,}` for at least `m` repetitions, and `{m,n}` for a bounded range (between `m` and `n` inclusive, greedy like PEG `*`/`+`):

```peg
@token
unicodeEscape <- '\\u' [0-9a-fA-F]{4}   # exactly 4 hex digits (`\u00A0`)

@token
ipv4Octet <- [0-9]{1,3}                 # 1 to 3 digits (`0`, `42`, `255`)

@token
minThreeDigits <- [0-9]{3,}             # 3 or more digits (`100`, `99999`)
```

When used inside a rule with `@skip` or `@default_skip(ws)`, trivia is automatically inserted between the repeated items just like `*` and `+`.
Leave no space after `{` (`e{2,4}`), which keeps bounded repetition unambiguous with trailing inline `{ ... }` action blocks.

### Case-Insensitive Literals (`'...'i`)

Append `i` immediately after a string literal (`'select'i` or `"from"i`) to match ASCII letters regardless of case (`SELECT`, `Select`, `select`), while still storing the exact original source bytes losslessly in the ECRS CST:

```peg
query <- 'select'i ws ident ws 'from'i ws ident
```

Non-ASCII bytes inside `'...'i` match verbatim.

### Character-Class Subtraction (`[... -- ...]`)

Use `--` inside `[...]` to subtract one character set (or built-in Unicode property) from another:

```peg
@token
consonant <- [a-z -- aeiou]                    # lowercase ASCII letters except vowels

@token
nonUnderscoreIdentChar <- [\p{XID_Continue} -- [_]]   # Unicode identifier chars except `_`
```

Subtraction lowers to `(!excluded included)` and also accepts another bracketed class on the right (`[a-z -- [aeiou]]`).

### Incremental Grammar Composition (`/=`, `=/`, `<super>`, `<never>`)

Calling `parse.peg.parsePegInto` multiple times on the same `Grammar` merges rules, `@extend(...)` Pratt operators, and `@fixit` blocks from separate files.
Because PEG choice (`A / B`) is ordered, overlays need explicit control over priority and disabling:

- **`Rule /= alt`** appends `alt` as a **lower-priority** alternative (`prev / alt`) — ideal for adding new statement or expression forms without shadowing existing ones.
- **`Rule =/ alt`** prepends `alt` as a **higher-priority** alternative (`alt / prev`) — needed when the new form shares a prefix with an older rule (for example, adding a new keyword-prefixed form ahead of an identifier-led fallback).
- **`<super>`** refers to the rule's previous body inside a normal `<-` redefinition, letting you wrap or extend it cleanly (`assignStmt <- <super> / declStmt` or `stmt <- decorator? <super>`).
- **`<never>`** unconditionally fails (`OpCode.failNever`) — the canonical way to disable extension rules in a strict dialect overlay (for example, turning off language extensions in a strict ISO C23 mode).

```peg
# Base grammar (`base.peg`)
stmt       <- assignStmt / returnStmt
extFeature <- 'async' ws stmt

# Overlay grammar (`overlay.peg`)
stmt       /= matchStmt          # becomes: (assignStmt / returnStmt) / matchStmt
stmt       =/ labeledStmt        # becomes: labeledStmt / ((assignStmt / returnStmt) / matchStmt)
assignStmt <- <super> / declStmt # wraps the earlier body of `assignStmt`
extFeature <- <never>            # disables `extFeature` cleanly in strict mode
```

If the base grammar sets `@word(...)`, `@default_skip(...)`, or `@indent_policy(...)`, overlays loaded into the same `Grammar` inherit those settings automatically.
Loading a base grammar and an overlay in D:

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

@pratt                           # auto-inherits the grammar's @skipped rule (or @pratt(ws) / @pratt(none))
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
@skipped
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

- Supported fixities: `prefix`, `postfix`, `left`, `right`, `nonassoc`, and `ternary`.
- **Ternary operators (`ternary`):** A ternary arm writes the **middle** syntax between the first and third operands — for example `'?' expr ':'` — and Pratt parses the first operand before `'?'` and the third operand right-associatively after `':'`:

```peg
@pratt
expr <- primary
  -- additive:
  | left add <- '+'
  -- ternary:
  @skip
  | ternary cond <- '?' expr ':'    # parses `a ? b : c ? d : e + 1` as `a ? b : (c ? d : (e + 1))`
```

  Each `cond` CST node holds three syntax operands (condition, then-branch, else-branch), accessible in `parse.codegen` bindings via `firstOperandOf`, `secondOperandOf`, and `thirdOperandOf`.
- Alphabetic literal operators (like `'not'`, `'and'`, `'or'`, `'in'`) automatically enforce `WordBoundaryMode.requireBoundary` so `nothing` is never split into `not` + `hing`.
- Longer literal operators automatically match before shorter prefixes (so `+=` and `==` are never split by `+` or `=`, even across precedence tiers).
- All trivia between operands and operators is recorded verbatim in the ECRS CST.
- You can still construct low-level Pratt tables programmatically in D via `parse.grammar.addPrattSpec`, `addPrattOperator`, `addPrattExprOperator`, `addPrattTier`, and `addPrattRuleLiteralOp`.

---

## 8. Context-Sensitive Parsing: Backreferences, Indentation, Mode Flags, and Hooks

Many real languages have a small amount of local context sensitivity — multi-quote raw strings whose closing delimiter must match the opening quote count, XML/HTML tags whose closing tag matches the opening tag name, heredocs, or Python/YAML/Haskell indentation blocks.

`libparse` supports these directly in `.peg` using a **persistent, backtrackable context arena** inside `parse.vm`:
- **Zero cost on context-free grammars:** Grammars that do not use captures, layout ops, mode flags, or context hooks skip all context work.
- **Automatic rollback on backtracking:** Every capture, indentation level, and mode flag pushed inside a speculative choice branch is undone in O(1) if that branch fails, so failed attempts never leak state into later alternatives.

### Scoped Captures and Backreferences (`$name = expr`, `$name`, `i$name`)

Use `$name = expr` to match `expr` and save its matched slice into slot `name`.
Later in the same scope, write `$name` to match the exact same bytes again, or `i$name` to match the same bytes ASCII case-insensitively.

#### Example 1: DOIR Multi-Quote Raw Strings

In DOIR and Creek, a raw string opens with 3 or more `"` characters (`"""`, `""""`, `"""""`, ...) and closes at the first run of **at least** that many quotes:

```peg
@token
@semantic(string)
RawString <- $q=('"""' '"'*) (!$q .)* $q '"'*
```

Step by step:
1. `$q = ('"""' '"'*)` greedily matches all opening quotes (`"""` -> 3 quotes, `""""` -> 4 quotes) and binds that exact slice to `$q`.
2. `(!$q .)*` scans forward one character at a time as long as `$q` does not match at the current position.
   Inside `""""contains """ triple""""`, `$q` is 4 quotes, so the inner `"""` fails `$q` and is consumed as normal body text.
3. `$q '"'*` consumes the closing quote run (and any trailing extra quotes when `run >= opening`).

If your language instead requires an **exact** quote-run match (ignoring *longer* quote runs inside the body, so `"""has """" inside"""` is valid), guard `$q` with `!'"'` and step across quote runs atomically:

```peg
@token
ExactRawString <- $q=('"""' '"'*) (!($q !'"') ('"'+ / .))* $q !'"'
```

#### Example 2: Rust, Lua, HTML, and Heredocs

Each of these uses the exact same capture + backreference primitive:

```peg
# Rust raw strings: `r###"hello "##" world"###`
@token
RustRaw <- 'r' $h='#'* '"' (!('"' $h) .)* '"' $h

# Lua long brackets: `[===[body [==] end]===]`
@token
LuaLong <- '[' $e='='* '[' (!(']' $e ']') .)* ']' $e ']'

# HTML tags with case-insensitive close tag (`i$tag` matches `</div>` for `<DIV>`)
HtmlTag <- '<' $tag=[a-zA-Z]+ '>' (!('</' i$tag '>') .)* '</' i$tag '>'

# Shell heredocs: `<<EOF\n...\nEOF` (using `<sol>` so indented `  EOF` does not terminate)
Heredoc <- '<<' $end=[A-Z]+ '\n' <until(<sol> $end ('\n' / !.))> <sol> $end '\n'?
```

#### Scoping Rules (`$name = expr` vs. `<push($name, expr)>` and `<scope(expr)>`)

- **Rule-local by default:** Captures bound with `$name = expr` are automatically scoped to the enclosing rule (so an inner rule binding `$q` never clobbers a caller's `$q`).
  Nested captures in the same rule (`$outer = ($inner = [a-z]+ '-' $inner) '=' $outer`) also work cleanly.
- **Cross-rule captures:** When one helper rule parses the opener and another parses the closer, wrap their common parent in `<scope(...)>` and bind the opener with `<push($name, expr)>` so the capture survives returning from the opener rule and gets cleaned up when `<scope(...)>` exits:

```peg
CrossRule <- <scope(OpenMark ':' CloseMark)>
OpenMark  <- <push($mark, [a-z]+)>
CloseMark <- $mark
```

#### Performance and Static Checks

The bytecode compiler automatically recognizes both `(!$q .)*` and `(!($q !'"') ('"'+ / .))*` and fuses them into a single `OpCode.scanUntilBackref` instruction (native byte-scanning speed instead of per-character bytecode dispatch).
It also propagates `FIRST` bytes through `$q`, so `RawString` still has `FIRST = {'"'}` and participates in O(1) `OpCode.predict` tables.
If a grammar references `$name` or `i$name` for a slot that is never captured anywhere, `compileGrammar` emits `WarningKind.unboundBackref`.

---

### Indentation, Alignment, and Scoped Mode Flags

`libparse` tracks indentation using a backtrackable **column stack** initialized at column `0` (representing top-level code).
Instead of a separate Python-style `INDENT`/`DEDENT` lexer pass, layout rules inspect and push visual column numbers directly during parsing.

#### Layout Annotations and Built-Ins

| Construct | Meaning |
| --- | --- |
| `@indent` (or `<indent(e)>`) | Requires current column **strictly greater** than the top of the indent stack, pushes it for the rule/scope, and pops it on exit (Python-style indented blocks). |
| `@align` (or `<align(e)>`) | Pushes the **current column** (even mid-line, without requiring `>`) for the rule/scope and pops it on exit (Haskell `let`/`do` or YAML block alignment). |
| `<same>` | Succeeds iff current column `==` top of the indent stack. |
| `<more>` / `<gt>` | Succeeds iff current column `>` top of the indent stack. |
| `<ge>` | Succeeds iff current column `>=` top of the indent stack. |
| `<dedent>` / `<lt>` | Succeeds iff current column `<` top of the indent stack (or at EOF when top `> 0`). |
| `<sol>` | Succeeds iff cursor is at column 0 (byte 0 or immediately after `\n`). |
| `@indent_policy(tabs: ..., width: N)` | Top-level directive controlling how `\t` advances the visual column: `tabstop` (advance to next multiple of `width`, default 8), `spaces` (each `\t` counts as 1), or `reject` (fail any layout check on lines containing `\t`). |

**Important rule of thumb:** All column checks (`@indent`, `@align`, `<same>`, `<more>`, `<ge>`, `<dedent>`) are **zero-width checks at the current cursor position**.
Right after `'\n'`, the cursor is still at column `0` *before* the leading spaces, so always consume horizontal whitespace (`hws <- [ \t]*`) **before** checking `<same>` or entering an `@indent` block!

#### Example 1: Python-Style Indented Blocks + Multi-Line Parentheses

```peg
@indent_policy(tabs: tabstop, width: 4)

# Top-level statements sit at column 0 (the initial indent stack top).
prog     <- blank* (hws <same> stmt blank*)* !.
stmt     <- def_stmt / expr_stmt
def_stmt <- 'def' hws ident '():' line_end blank* hws block

# On entry, `hws` has already moved the cursor to the first token of the indented line.
# `@indent` verifies `col > parentCol`, pushes `col`, and pops it when `block` returns.
# Dedenting (even multiple levels at once!) simply makes `<same>` fail so the loop ends.
@indent
block <- stmt (blank* hws <same> stmt)*

expr_stmt <- expr line_end?
expr      <- paren_expr / ident

# Inside `( ... )`, `@with(free_layout)` enables the `free_layout` flag for this subtree,
# allowing newlines and arbitrary indentation inside `layout_ws` just like Python.
@with(free_layout)
paren_expr <- '(' layout_ws expr (layout_ws '+' layout_ws expr)* layout_ws ')'
layout_ws  <- (<if(free_layout)> [ \t\r\n] / <unless(free_layout)> [ \t])*

blank    <- [ \t]* ('#' [^\n]*)? '\n'
line_end <- [ \t]* ('#' [^\n]*)? ('\n' / !.)
@token
ident    <- [a-z_][a-z0-9_]*
@skipped
hws      <- [ \t]*
```

Trace the indent stack on this input:

```python
def outer():       # col 0 == top (0) -> matches `def_stmt`
    def inner():   # `hws` moves to col 4 -> `@indent` pushes 4 (stack: [0, 4])
        alpha      # `hws` moves to col 8 -> `@indent` pushes 8 (stack: [0, 4, 8])
		beta       # `\t\t` == col 8 under `tabstop, width: 4` -> `<same>` passes!
    (              # `hws` moves to col 4 -> `<same>` fails for inner (4 != 8),
x +                # inner `block` pops 8 (stack: [0, 4]), outer `<same>` passes (4 == 4)!
      y            # inside `paren_expr`, `free_layout` is on so `\n` and col 0 are allowed.
    )
done               # col 0 != 4 -> outer `block` pops 4 (stack: [0]), top-level `<same>` passes!
```

Notice how multi-level dedents need no synthetic `DEDENT` tokens at all: when `done` appears at column 0, every inner `<same>` loop exits cleanly and unwinds the indent stack back to column 0.

#### Example 2: Haskell / YAML Column Alignment (`@align`)

When items align to the column of the first item (even mid-line after `let `), use `@align` instead of `@indent`:

```peg
doc <- 'let' ' ' bindings 'in' ' ' ident '\n'? !.

# Cursor is right after `let ` (column 4). `@align` pushes 4 without requiring `4 > 0`.
@align
bindings <- binding (hws <same> binding)*
binding  <- ident ' ' '=' ' ' value '\n' (hws <more> value '\n')*
value    <- <ge> ident
```

This parses:

```haskell
let alpha = one
      two
    beta = three
in done
```

Here `alpha` and `beta` must both start at column 4 (`<same>`), continuation line `two` must be strictly deeper than column 4 (`<more>`), and `in` at column 0 ends `bindings`.

#### Scoped Mode Flags (`@with`, `@without`, `<if>`, `<unless>`)

Scoped mode flags are backtrackable boolean toggles useful whenever syntax rules change inside a delimited region (suspending layout inside `(...)` / `[...]`, disabling struct literals inside Rust `if` conditions, or guarding adjacent-quote fallbacks in C/Creek):
- Rule-level: `@with(flag)` enables `flag` for the duration of the rule; `@without(flag)` disables it.
- Inline expression-level: `<with(flag, expr)>` and `<without(flag, expr)>` toggle `flag` for just `expr`.
- Queries: `<if(flag)>` succeeds iff `flag` is enabled; `<unless(flag)>` succeeds iff `flag` is disabled (all flags start disabled).

#### Editor Folding and Incremental Reparsing

- `parse.editor.collectFoldingRanges` automatically emits `FoldingKind.block` folding ranges for every multi-line `@indent` and `@align` node (no `@fold` annotation needed).
- `parse.vm.parseIncremental` seeds ancestor indentation before reparsing an incremental anchor, and automatically falls back to a full reparse whenever an edit breaks indentation balance or unbalances a multi-quote `"""..."""` raw string inside a delimited block.

---

### Stateless and Backtrack-Safe Context Hooks (`@hook(name)`)

When a token genuinely needs custom D logic (for example, consulting an external table or complex indentation/delimiter arithmetic), declare `@hook(name)` on a rule (or inline `<hook(name)>`) in `.peg` and register the callback in D before calling `compileGrammar`:

- **Stateless hook (`registerLexicalHook` / `LexicalHookFn`):** Receives `(source, offset, userData)` and returns `LexicalMatch(endOffset, tokenKind, true)` or `LexicalMatch.init`.
  The built-in `parse.grammar.matchMultiQuoteRawString` remains available here.
- **Backtrack-safe context hook (`registerContextHook` / `ContextHookFn`):** Also receives `ref parse.grammar.ContextHookView context`, giving read/write access to the VM's persistent context arena:
  - `context.peekCapture(context.vmState, slot)` — active slice bound to `slot`, or null.
  - `context.pushCapture(context.vmState, slot, startByte, endByte)` — pushes a backtrackable capture onto `slot` (automatically undone if an enclosing choice fails!).
  - `context.currentIndent(context.vmState)` — current top indentation column.
  - `context.columnAt(context.vmState, offset)` — visual column at `offset` under `indentPolicy`.
  - `context.isFlagSet(context.vmState, flag)` — whether scoped mode `flag` is enabled.

```peg
@with(enabled)
doc <- (bad_branch / good_branch) !.
bad_branch  <- key ':' '!' check_key    # fails at '!', rolling back `push_key`'s capture
good_branch <- key ':' check_key        # runs cleanly with fresh state

@hook(push_key)
key <- [a-z]+

@hook(check_key)
check_key <- [a-z]+
```

```d
parse.grammar.LexicalMatch pushKeyHook(const(char)[] source, size_t offset, void* userData, ref parse.grammar.ContextHookView context) @nogc nothrow {
	const slot = *cast(const(parse.grammar.CaptureSlotId)*) userData;
	size_t cursor = offset;
	while (cursor < source.length && source[cursor] >= 'a' && source[cursor] <= 'z') ++cursor;
	if (cursor == offset || !context.pushCapture(context.vmState, slot, offset, cursor))
		return parse.grammar.LexicalMatch.init;
	return parse.grammar.LexicalMatch(cursor, parse.grammar.invalidToken, true);
}

immutable slot = parse.grammar.internCaptureSlot(grammar, "hook_key");
immutable hookId = parse.grammar.registerContextHook(grammar, "push_key", &pushKeyHook, &slot);
assert(hookId != parse.grammar.noHook);
```

`compileGrammar` validates every `@hook(name)` / `<hook(name)>` reference up front and fails with `WarningKind.undefinedHook` if any named hook was not registered.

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

- Structural CST nodes are `ecrs.registry.EntityId` entities carrying `SyntaxNode` (with `startByte`, `byteLength`, `firstToken`, `tokenCount`, and optional `fieldId` folded inline into 32 bytes), `Children`, and `Parent` components (`parse.cst.CstView` works directly with every `fp.tree` algorithm and `ecrs.datalog`).
- In the default `CstStorageMode.compact` mode, leaf tokens and trivia live in a contiguous `DocumentTokens` (`TokenEntry[]`) ECRS component on the document root, while `@token` rules carrying `@action(...)` or a named field (`field:expr`) are still materialized as ECRS entities so actions and field queries attach directly to them. Query leaves via `parse.cst.documentTokensOf`, `parse.cst.tokensOf`, `parse.cst.tokenTextOf`, `parse.cst.tokenAtOffset`, and `parse.cst.findDirectTokenByRule`, or opt into `CstStorageMode.expanded` via `ParseOptions.storageMode` when every leaf must be an ECRS entity.
- The verbatim source lives in `DocumentSource` on the root entity.
- Diagnostics and quick-fixes live as entities linked from `DocumentDiagnostics` with `DiagnosticInfo` and `DiagnosticTarget`.

### Named CST Child Fields (`field:expr`)

When a rule has multiple children of the same type (for example `if cond thenBranch elseBranch`, or `target = value` with optional trailing `tag` identifiers), indexing `childrenOf(store, node)[0]` breaks whenever optional clauses or grammar edits shift child positions.

Prefix any sub-expression with `field:` to stamp `SyntaxNode.fieldId` directly onto the resulting child CST entity (promoting a single `@token` to an entity automatically in compact mode):

```peg
@default_skip(ws)
assign <- target:ident '=' value:expr ';' (tag:ident)*
```

Query named fields directly from D (or through generated `targetOf` / `valueOf` / `tagCountOf` wrappers from `parse.codegen`, or `parse_compiled_field_id` / `parse_tree_node_field` / `parse_tree_child_by_field` in the C API):

```d
immutable targetField = parse.grammar.findCompiledField(compiled, "target");
immutable tagField    = parse.grammar.findCompiledField(compiled, "tag");

immutable targetNode = parse.cst.findChildByField(store, assignEntity, targetField);
assert(parse.cst.textOf(store, root, targetNode) == "x");
assert(parse.cst.fieldOf(store, targetNode) == targetField);

// Repeated fields use `countChildrenByField` and an occurrence index (`0, 1, ...`).
immutable tagCount  = parse.cst.countChildrenByField(store, assignEntity, tagField);
immutable secondTag = parse.cst.findChildByField(store, assignEntity, tagField, 1);
```

When you edit inside a balanced `@braces` / `@parens` / `@brackets` block or `@top` item, `parse.vm.parseIncremental` reparses only that subtree and splices it in place:

```d
immutable updated = parse.vm.parseIncremental(
	compiled,
	parsed.tree.store,
	parsed.tree.root,
	parse.cst.SourceEdit(editStart, editOldEnd, "42"),
);
assert(updated.ok);
assert(!updated.stats.fellBackToFull);
assert(updated.stats.reusedNodes > 0);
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
- `enum RuleId` and `enum FieldId` + `verifyCompiledLayout(compiled)` to catch `.peg` / binding drift immediately at startup.
- Typed CST wrapper structs (`ProgNode`, `ExprNode`, `AddNode`, ...), downcasts (`asProg`), direct child accessors (`exprOf`, `exprCountOf`), named field accessors (`targetOf`, `valueOf`, `tagCountOf`), and Pratt operand helpers (`operandOf`, `leftOperandOf`, `rightOperandOf`, `firstOperandOf`, `secondOperandOf`, `thirdOperandOf`).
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
immutable edited = parse.query.setDocumentText(engine, doc, "fn alpha {\n  six\n}\nfn beta {\n  two\n}\n");
assert(edited.ok);
assert(!edited.stats.fellBackToFull);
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
| `Rule /= alt`, `Rule =/ alt`, `<super>`, `<never>` | Append/prepend alternative to an existing rule, reference previous body, or unconditional failure |
| `Name(a, b) <- expr`, `Name(x, y)` | Parameterized compile-time template rule definition and instantiation |
| `A / B` | Ordered choice (try `A`, then `B`) |
| `A B` | Sequence |
| `e*`, `e+`, `e?`, `e{n}`, `e{m,}`, `e{m,n}` | Repetition (unbounded, optional, exact, at-least, bounded range) |
| `&e`, `!e` | Positive / negative zero-width lookahead |
| `!.` | End of input |
| `.` | Any single UTF-8 codepoint |
| `'abc'`, `"abc"`, `'abc'i` | Exact or ASCII case-insensitive literal with escapes (`\n`, `\t`, `\xHH`, `\uHHHH`, `\UHHHHHHHH`, `\\`, `\'`, `\"`) |
| `` `kw` ``, `@word(Rule)`, `@keyword`, `<reserved>` | Word-bounded keyword literal (highlighted as a keyword) and auto-collected reserved keyword set |
| `[a-z0-9]`, `[^"\n]`, `[a-z -- aeiou]`, `\p{XID_Start}`, `\P{White_Space}` | Character class, class subtraction (`--`), or O(1) built-in Unicode property |
| `field:expr` | Named CST child field (`SyntaxNode.fieldId`) |
| `$name = expr`, `<push($name, e)>`, `$name`, `i$name`, `<scope(e)>` | Backtrackable scoped captures and exact / case-insensitive backreferences |
| `@align`, `@indent`, `<align>`, `<indent>`, `<sol>`, `<same>`, `<more>`/`<gt>`, `<ge>`, `<dedent>`/`<lt>` | Column alignment and indentation-sensitive layout scopes and checks |
| `@with(flag)`, `@without(flag)`, `<with(flag, e)>`, `<without(flag, e)>`, `<if(flag)>`, `<unless(flag)>` | Scoped mode flags for layout suspension and contextual syntax modes |
| `@indent_policy(tabs: spaces\|tabstop\|reject, width: N)`, `@default_skip(ws)` | Top-level indentation tab policy and default auto-skip directives |
| `( expr )` | Grouping |
| `^`, `^label`, `^"msg"`, `^label("msg")` | Cut / commit or explicit custom diagnostic failure |
| `e~label(rec)`, `e~label`, `<until(stop)>`, `<sync(stop)>` | Labeled recovery handler and skip-to-delimiter recovery helpers |
| `@token`, `@skipped`, `@inline`, `@top`, `@symbol`, `@fold`, `@braces`, `@parens`, `@brackets`, `@skip`, `@skip(ws\|none)`, `@expect("...")`, `@hook(name)`, `@semantic(kind)`, `@action(name)` | Rule metadata, auto-skip, diagnostics, hooks, semantic tokens, and named actions |
| `@pratt`, `@pratt(ws)`, `@pratt(none)` | Built-in Pratt expression rule with tightest-first `--` / `-- name:` tiers and `\| fixity name <- pattern` arms (`prefix`, `postfix`, `left`, `right`, `nonassoc`, `ternary`) |
| `@extend(expr, fixity, anchor)` | Cross-file Pratt extension (`top`, `bottom`, `same: target`, `above: target`, `below: target`) |
| `@fixit(code) { bad: "..." good: "..." message: "..." ... }` | Top-level declarative `bad` -> `good` fix-it block (`bad`, `good`, `message`, optional `title`, `code`, `tier`, repeatable `sample: k = "..."`) |
| `Rule <- expr { ... }` | Verbatim trailing inline action block (for external runtimes / JIT compilers) |
