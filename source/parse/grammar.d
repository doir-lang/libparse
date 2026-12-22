/// Committed/predictive PEG and Pratt grammar IR, static grammar linter, and bytecode compiler.
/// Grammars are constructed into a mutable `Grammar` arena and compiled into a self-contained `CompiledGrammar` holding bytecode, `FIRST`/`FOLLOW` sets, predictive dispatch tables, Pratt tables, lexical hooks, and static lint warnings.
module parse.grammar;

static import fp.algorithms;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.string.ascii;
static import fp.string.unicode;
static import fp.string.utf;
static import std.algorithm.sorting;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Identifier of a rule inside a `Grammar` or `CompiledGrammar`.
alias RuleId = uint;

/// Identifier of an expression node inside a `Grammar`.
alias ExprId = uint;

/// Identifier of a failure or recovery label inside a `Grammar` or `CompiledGrammar`.
alias LabelId = uint;

/// Identifier of a leaf token kind.
alias TokenKind = ushort;

/// Identifier of a registered lexical hook.
alias HookId = ushort;

/// Identifier of a Pratt expression table.
alias PrattId = ushort;

/// Identifier of a named capture slot (`$name`) in the backtrackable context arena.
alias CaptureSlotId = ushort;

/// Identifier of a named CST child field (`field:expr`).
alias FieldId = ushort;

/// Identifier of a scoped boolean layout/mode flag (`@with(flag)` / `<if(flag)>`).
alias FlagId = ushort;

/// Sentinel indicating no rule.
enum RuleId invalidRule = uint.max;

/// Sentinel indicating no expression.
enum ExprId invalidExpr = uint.max;

/// Sentinel indicating no failure label.
enum LabelId invalidLabel = uint.max;

/// Sentinel indicating no explicit token kind.
enum TokenKind invalidToken = ushort.max;

/// Reserved token kind of a leaf matched by a backtick keyword; `parse.editor.collectSemanticTokens` classifies it as `SemanticKind.keyword`.
enum TokenKind keywordToken = ushort.max - 1;

/// Sentinel indicating no lexical hook.
enum HookId noHook = ushort.max;

/// Sentinel indicating no Pratt table.
enum PrattId invalidPratt = ushort.max;

/// Sentinel indicating no capture slot.
enum CaptureSlotId invalidCaptureSlot = ushort.max;

/// Sentinel indicating no CST field label.
enum FieldId invalidField = ushort.max;

/// Sentinel indicating no scoped mode flag.
enum FlagId invalidFlag = ushort.max;

/// Sentinel indicating no predictive jump target in a `PredictTable`.
enum uint noTarget = uint.max;

/// Maximum number of rules permitted in a single grammar.
enum size_t maxRuleCount = 65_536;

/// Maximum number of expression nodes permitted in a single grammar.
enum size_t maxExprCount = 262_144;

/// Maximum expression tree nesting depth accepted during analysis and compilation.
enum size_t maxExpressionDepth = 128;

/// Maximum fixed-point iterations for `FIRST` and `FOLLOW` set computation.
enum size_t maxFixpointIterations = 256;

/// Maximum number of operators in a single grammar's Pratt tables.
enum size_t maxPrattOperators = 1024;

/// Maximum length of a single character class range list.
enum size_t maxCharClassRanges = 4096;

/// Maximum number of interned failure labels in a single grammar (`ushort.max` reserved for `invalidLabel`).
enum size_t maxLabelCount = ushort.max;

/// Maximum number of interned capture slots in a single grammar.
enum size_t maxCaptureSlots = 4096;

/// Maximum number of interned CST field labels in a single grammar.
enum size_t maxFieldCount = 4096;

/// Maximum number of interned scoped mode flags in a single grammar.
enum size_t maxFlagCount = 4096;

/// Maximum explicit repetition count permitted by bounded `{m,n}` syntax.
enum size_t maxRepetitionCount = 64;

/// Expression node tag inside a `Grammar`.
enum ExprKind : ubyte {
	empty, /// Epsilon: succeeds consuming zero bytes.
	anyChar, /// Matches any single UTF-8 codepoint.
	literal, /// Exact UTF-8 byte sequence.
	charClass, /// Sorted Unicode codepoint ranges (positive or negated).
	sequence, /// Ordered concatenation of child expressions.
	choice, /// Ordered PEG choice across child alternatives.
	zeroOrMore, /// Greedy zero-or-more repetition.
	oneOrMore, /// Greedy one-or-more repetition.
	optional, /// Optional zero-or-one match.
	andPredicate, /// Zero-width positive lookahead.
	notPredicate, /// Zero-width negative lookahead.
	ruleRef, /// Invocation of another rule by `RuleId`.
	cut, /// Explicit commit point preventing silent backtracking out of the enclosing choice branch.
	labeledFail, /// Raises a labeled failure to the nearest matching recovery handler.
	recover, /// Wraps a body expression with a recovery handler for a failure label.
	pratt, /// Built-in Pratt precedence-climbing expression.
	lexicalHook, /// Invokes a registered context-sensitive lexical hook callback.
	token, /// Wraps a child expression as an explicit leaf token.
	never, /// Always fails consuming zero bytes (`<never>`).
	capture, /// Captures matched byte span of `first` (`ExprId`) into slot `second` (`CaptureSlotId`).
	backref, /// Matches active captured slice of slot `first` (`CaptureSlotId`) under `second` (`BackrefMode`).
	contextScope, /// Saves and restores the VM context stack head around `first` (`ExprId`).
	layoutOp, /// Column, indentation, or scoped flag operation `first` (`LayoutOpKind`) with optional `second` (`FlagId`).
	field, /// Attaches CST field label `second` (`FieldId`) to the child matched by `first` (`ExprId`).
	failMessage, /// Commits and raises failure with `customErrors[first]` and optional label `second` (`LabelId`).
	namedHook, /// Deferred `@hook(name)` referencing `hookNames[first]`, resolved to `HookId` during `compileGrammar`.
	reservedWord, /// Deferred `<reserved>` matching any registered keyword in `Grammar.reservedKeywords` at a word boundary.
}

/// Lifetime scope policy for a `capture` expression.
enum CaptureScopeKind : ubyte {
	local, /// Scoped automatically to the enclosing rule or explicit `contextScope`.
	dynamic, /// Persists across rule calls until an enclosing `contextScope` exits or backtracks.
}

/// Byte comparison policy for a `backref` expression.
enum BackrefMode : ubyte {
	exact, /// Exact byte-for-byte comparison (`$name`).
	caseInsensitive, /// ASCII case-insensitive comparison (`i$name`).
}

/// Column, indentation, or scoped mode-flag operation executed by `ExprKind.layoutOp`.
enum LayoutOpKind : ubyte {
	sol, /// Start of line (`offset == 0 || source[offset - 1] == '\n'`).
	alignCol, /// Pushes the current visual column onto the indentation stack.
	indentMore, /// Requires current visual column to exceed the active indentation and pushes it.
	checkSame, /// Zero-width predicate requiring current visual column to equal the active indentation.
	checkMore, /// Zero-width predicate requiring current visual column to exceed the active indentation.
	checkGe, /// Zero-width predicate requiring current visual column to be at least the active indentation.
	checkLt, /// Zero-width predicate requiring current visual column to be strictly less than the active indentation.
	setFlag, /// Enables scoped boolean mode flag `second` (`FlagId`).
	clearFlag, /// Disables scoped boolean mode flag `second` (`FlagId`).
	checkFlag, /// Zero-width predicate succeeding when scoped mode flag `second` is enabled.
	checkNotFlag, /// Zero-width predicate succeeding when scoped mode flag `second` is disabled.
}

/// Rule-level layout scope policy configured by `@align` or `@indent`.
enum LayoutScopeKind : ubyte {
	none, /// No automatic rule-level indentation scope.
	align_, /// Pushes current visual column on rule entry and pops it on exit (`@align`).
	indent, /// Requires column > active indent on rule entry, pushes it, and pops on exit (`@indent`).
}

/// Rule-level scoped mode flag policy configured by `@with(flag)` or `@without(flag)`.
enum FlagScopeMode : ubyte {
	none, /// No automatic flag change on rule entry.
	enable, /// Enables the rule's `withFlag` for the duration of the rule (`@with(flag)`).
	disable, /// Disables the rule's `withFlag` for the duration of the rule (`@without(flag)`).
}

/// Tab measurement policy used by layout column computations.
enum TabPolicy : ubyte {
	spaces, /// Counts each `\t` as 1 column.
	tabstop, /// Advances `\t` to the next multiple of `tabWidth`.
	reject, /// Fails layout predicates whenever a `\t` appears in the line prefix.
}

/// Grammar-wide indentation measurement policy (`@indent_policy(...)`).
struct IndentPolicy {
	TabPolicy tabs = TabPolicy.tabstop; /// How `\t` characters advance the visual column.
	ubyte tabWidth = 8; /// Tab stop width when `tabs == TabPolicy.tabstop`.
}

/// Structural role of a rule for CST classification and editor queries.
enum RuleRole : ubyte {
	syntax, /// Ordinary syntax rule producing a `NodeKind.rule` node.
	token, /// Lexical rule producing a `NodeKind.token` leaf node.
	trivia, /// Whitespace or comment rule producing a `NodeKind.trivia` node.
	symbol, /// Declaration or definition surfaced in document symbols.
	foldable, /// Multi-line region surfaced in folding ranges.
	recovery, /// Helper rule intended only for recovery.
	inlined, /// Transparent helper rule that emits no CST wrapper node and may be bytecode-inlined.
}

/// Semantic highlighting category attached to a rule.
enum SemanticKind : ubyte {
	none, /// No semantic token classification.
	keyword, /// Language keyword.
	identifier, /// General identifier.
	type, /// Type name or type expression.
	function_, /// Function name or call target.
	number, /// Numeric literal.
	string_, /// String or character literal.
	comment, /// Line or block comment.
	operator_, /// Operator symbol.
	punctuation, /// Delimiter or separator punctuation.
	parameter, /// Function parameter name.
	variable, /// Variable or binding name.
}

/// Balanced delimiter pair associated with a rule for incremental anchors and folding.
enum DelimiterKind : ubyte {
	none, /// Not a delimited container.
	braces, /// Curly braces `{ ... }`.
	parens, /// Parentheses `( ... )`.
	brackets, /// Square brackets `[ ... ]`.
}

/// Whether a rule represents a top-level item for incremental reparsing anchors.
enum TopLevelPolicy : ubyte {
	normal, /// Ordinary nested rule.
	topLevelItem, /// Direct top-level item under the start rule.
}

/// Kind of semantic action attached to a rule.
enum ActionKind : ubyte {
	none, /// No semantic action attached.
	named, /// Named action hook (`@action(name)`) resolved dynamically through an action registry.
	inlineSource, /// Verbatim inline `{ ... }` action source payload for an external runtime or JIT compiler.
}

/// Polarity of a character class expression.
enum NegationMode : ubyte {
	positive, /// Matches codepoints inside the ranges.
	negated, /// Matches codepoints outside the ranges.
}

/// Fixity and associativity of a Pratt operator.
enum OperatorKind : ubyte {
	prefix, /// Unary prefix operator with `rightPower`.
	infixLeft, /// Left-associative binary operator.
	infixRight, /// Right-associative binary operator.
	infixNonAssoc, /// Non-associative binary operator (rejects unparenthesized chaining at the same precedence level).
	postfix, /// Unary postfix operator with `leftPower`.
	ternary, /// Right-associative mixfix/ternary operator (such as `? expr :`) with arity 3.
}

/// How a `PrattSpec` selects the trivia rule skipped around operators.
enum PrattTriviaMode : ubyte {
	explicit, /// Use `PrattSpec.triviaRule` verbatim (`invalidRule` disables trivia skipping).
	useGrammarTrivia, /// Inherit `Grammar.triviaRule` at `compileGrammar` time.
}

/// How a declarative `PrattRuleOp` positions itself in its target Pratt rule's precedence ladder.
enum PrattAnchorKind : ubyte {
	inlineTier, /// Belongs to inline tier `tierIndex` in `Grammar.prattTiers`.
	top, /// Insert a new tightest tier above all existing tiers.
	bottom, /// Insert a new loosest tier below all existing tiers.
	sameAs, /// Join the tier containing `anchorName` (tier name or operator rule name).
	above, /// Insert a new tier immediately above `anchorName`'s tier (tighter).
	below, /// Insert a new tier immediately below `anchorName`'s tier (looser).
}

/// Whether a literal Pratt operator requires a non-identifier boundary after its text.
enum WordBoundaryMode : ubyte {
	none, /// Symbol operator matched directly.
	requireBoundary, /// Keyword operator that must not be followed by an ASCII identifier byte.
}

/// Static diagnostic category reported during grammar compilation.
enum WarningKind : ubyte {
	prefixShadowing, /// An earlier literal alternative is a strict prefix of a later alternative.
	unreachableAlternative, /// A nullable alternative makes a later alternative unreachable.
	uncommittedKeyword, /// A multi-term choice alternative starts with a keyword literal without a cut.
	leftRecursion, /// A rule can invoke itself without consuming input.
	undefinedRule, /// A rule reference targets a rule with no body.
	invalidPratt, /// A Pratt extension references an unknown target rule or anchor, or exceeds the tier limit.
	undefinedHook, /// A `@hook(name)` annotation references a lexical hook that was not registered.
	unboundBackref, /// A backreference `$name` references a capture slot that is never captured in the grammar.
}

/// Compilation strategy for a `FixitExample`.
enum FixitTier : ubyte {
	automatic, /// Use Tier 2 when `badTemplate` contains metavariables, otherwise Tier 1 failure fingerprints.
	fingerprint, /// Index `(ruleStackSuffix, expected, unexpected)` for zero-overhead Tier 1 diagnostic matching.
	errorProduction, /// Compile into a failure-only Tier 2 bytecode production capturing metavariable subtrees.
}

/// Concrete sample value bound to a template metavariable for build-time self-verification.
struct MetaSample {
	fp.string.String name; /// Metavariable name without the leading `$`.
	fp.string.String sampleText; /// Concrete source text substituted during verification.
}

/// Declarative `bad` -> `good` diagnostic and quick-fix example.
struct FixitExample {
	fp.string.String code; /// Short diagnostic code (such as `"D001"`).
	fp.string.String message; /// Human-readable diagnostic message.
	fp.string.String fixTitle; /// Menu title for the synthesized quick-fix.
	fp.string.String badTemplate; /// Erroneous syntax pattern, optionally containing `$var:RuleName` metavariables.
	fp.string.String goodTemplate; /// Replacement template, optionally referencing `$var` captures.
	fp.dynarray.DynamicArray!MetaSample samples; /// Sample bindings instantiating concrete `bad` and `good` verification strings.
	FixitTier tier = FixitTier.automatic; /// Selected compilation tier.
}

/// Collection of declarative `FixitExample` entries before compilation.
/// Release with `scope(exit) free(set)`.
struct FixitSet {
	fp.dynarray.DynamicArray!FixitExample examples; /// Registered examples in priority order.
}

/// Bytecode opcode executed by `parse.vm`.
enum OpCode : ubyte {
	halt, /// Stops execution cleanly.
	matchLiteral, /// Matches `literals[operand]`.
	matchByte, /// Matches single literal byte `cast(char) aux` (`operand` indexes `literals` for diagnostics).
	matchTwoBytes, /// Matches two literal bytes packed in `aux` (`operand` indexes `literals` for diagnostics).
	matchLiteralToken, /// Matches `literals[operand]` and emits it as one leaf of token kind `aux`.
	matchByteOrJump, /// Matches single literal byte `cast(char) aux`, or jumps to `operand` without failing.
	matchTwoBytesOrJump, /// Matches two literal bytes packed in `aux`, or jumps to `operand` without failing.
	matchCharClass, /// Matches one UTF-8 codepoint against `charClasses[operand]`.
	matchCharClassOrJump, /// Matches one UTF-8 codepoint against `charClasses[aux]`, or jumps to `operand` without failing.
	matchCharClassStar, /// Greedily matches zero or more UTF-8 codepoints against `charClasses[operand]`.
	matchCharClassPlus, /// Greedily matches one or more UTF-8 codepoints against `charClasses[operand]`.
	matchCharClassPair, /// Matches one codepoint in `charClasses[aux]` followed by zero or more codepoints in `charClasses[operand]`.
	notCharClass, /// Negative lookahead failing if the next codepoint matches `charClasses[operand]`.
	notLiteral, /// Negative lookahead failing if the input starts with `literals[operand]`.
	notKeywordSet, /// Negative lookahead failing if the input matches any keyword in `keywordSets[operand]` at a word boundary.
	peekByte, /// Positive zero-width lookahead succeeding if the next byte equals `cast(char) aux` (`operand` indexes `literals` for diagnostics).
	matchEof, /// Matches end-of-input without consuming bytes (`!.`).
	scanUntilByte, /// Greedily scans bytes until ASCII byte `cast(char) operand` or EOF (`(!'x' .)*`).
	scanUntilTwoBytes, /// Greedily scans bytes until ASCII byte pair packed in `operand` or EOF (`(!'*/' .)*`).
	skipTriviaFast, /// Scans ASCII trivia inlined via `fastTrivia[operand]`, falling back to `call` on comments or non-ASCII.
	matchByteToken, /// Matches single byte `cast(char) flags` (`operand` indexes `literals`) and emits a `leafToken` for rule `aux`.
	matchByteTrivia, /// Matches single ASCII byte `cast(char) aux` (`operand` indexes `literals`) and inline-scans trailing ASCII trivia specified by the immediately following `skipTriviaFast` instruction, jumping over it on fast-path completion.
	matchTokenPair, /// Scans an identifier-like `@token` rule (`tokenPairs[operand]`) inline without a call frame, falling back to `call` on non-ASCII or bailout prefix.
	matchTokenPairTrivia, /// Scans an identifier-like `@token` rule (`tokenPairs[operand]`) followed by the trailing ASCII trivia specified by the immediately following `skipTriviaFast` instruction, jumping over it on fast-path completion.
	matchAny, /// Matches any single UTF-8 codepoint.
	call, /// Invokes rule `operand`.
	callToken, /// Invokes simple leaf `@token` rule `aux` directly at entry PC `operand` (with optional fast single-byte shortcut in `flags`).
	callTokenTrivia, /// Invokes simple leaf `@token` rule `aux` at `operand`, matching `flags` plus the trailing ASCII trivia specified by the immediately following `skipTriviaFast` instruction inline on the fast path.
	ret, /// Returns from the current rule frame.
	choice, /// Pushes a backtrack frame jumping to `operand` on failure (`flags == 1` marks a negative lookahead frame).
	commit, /// Pops the top backtrack frame and jumps to `operand`.
	partialCommit, /// Updates the top backtrack frame and loops back to `operand`.
	backCommit, /// Pops the top backtrack frame, restores offset and CST mark, and jumps to `operand`.
	failTwice, /// Pops the top backtrack frame and fails immediately.
	cut, /// Commits the nearest enclosing choice frame with optional label `operand`.
	throwLabel, /// Raises labeled failure `operand`.
	pushRecover, /// Pushes a recovery frame for label `aux` (`ushort.max` = `invalidLabel`) jumping to handler `operand`.
	popRecover, /// Pops the active recovery frame on normal completion.
	predict, /// Dispatches via `predictTables[operand]` on the next input byte.
	jumpIfNotFirst, /// Jumps to `operand` when the next input byte (or EOF) is outside `firstMasks[aux]`.
	jumpIfNotByte, /// Jumps to `operand` when at EOF or the next byte does not equal `cast(char) aux`.
	jumpIfNotTwoBytes, /// Jumps to `operand` when the next two bytes do not match packed `aux`.
	guardTriviaByte, /// Conservatively scans ASCII whitespace of `fastTrivia[aux]` without mutating state and jumps to `operand` when the following byte is not `cast(char) flags`.
	matchTriviaByteOrJump, /// Scans ASCII whitespace of `fastTrivia[aux]` and matches `cast(char) flags` (advancing to `pc + 2`), jumps to `operand` on mismatch, or falls through to `pc + 1` on comment/non-ASCII bailout.
	jump, /// Unconditional jump to `operand`.
	pratt, /// Runs Pratt precedence climbing for `prattSpecs[operand]`.
	lexicalHook, /// Invokes `hooks[operand]`.
	syncToFollow, /// Recovers by syncing to `FOLLOW(operand)` into an error node.
	openToken, /// Opens an explicit leaf token of kind `operand`.
	closeToken, /// Closes the active leaf token.
	captureMetaStart, /// Starts capturing metavariable slot `operand` in an error production.
	captureMetaEnd, /// Ends capturing metavariable slot `operand` in an error production.
	failNever, /// Fails unconditionally without advancing (`ExprKind.never`).
	failMessage, /// Commits and raises failure with `customErrors[operand]` and optional label `aux` (`ushort.max` = `invalidLabel`).
	scopeEnter, /// Pushes a backtrackable context scope marker onto `contextArena`.
	scopeExit, /// Restores the VM context stack head to the matching `scopeEnter` marker.
	captureBegin, /// Records the current input offset before capturing slot `operand`.
	captureEnd, /// Commits the span since `captureBegin` into slot `operand` on `contextArena`.
	matchBackref, /// Matches the active captured slice of slot `operand` (`flags`: `BackrefMode`).
	scanUntilBackref, /// Scans bytes until the active captured slice of slot `operand` (`flags`: bit 0 = exact-run guard byte in `aux`, bit 1 = case-insensitive).
	layoutOp, /// Executes `LayoutOpKind` in `aux` with optional `FlagId` in `operand`.
	fieldBegin, /// Records the event stream mark before labeled child field `operand` (`FieldId`).
	fieldEnd, /// Attaches `FieldId` in `operand` to the CST child emitted since `fieldBegin`.
	matchKeywordSet, /// Matches any keyword in `keywordSets[operand]` (longest-first) respecting its optional word boundary.
}

/// 256-bit byte set tracking `FIRST` or `FOLLOW` lead bytes alongside nullability and end-of-input membership.
struct ByteSet {
	ulong[4] bits = [0, 0, 0, 0]; /// Four 64-bit words covering byte values `0 .. 255`.
	bool nullable = false; /// Whether the expression can match zero bytes.
	bool matchesEof = false; /// Whether end-of-input belongs to this set.
}

/// Result returned by a `LexicalHookFn` callback.
struct LexicalMatch {
	size_t endOffset = 0; /// Exclusive UTF-8 byte offset where the matched token ends.
	TokenKind tokenKind = invalidToken; /// Token kind reported for the matched span.
	bool matched = false; /// True if the hook matched starting at `offset`.
}

/// Context-sensitive lexical hook callback invoked by `OpCode.lexicalHook`.
alias LexicalHookFn = LexicalMatch function(const(char)[] source, size_t offset, void* userData) @nogc nothrow;

/// Backtrack-safe read/push view into the VM context arena passed to `ContextHookFn` callbacks.
struct ContextHookView {
	void* vmState = null; /// Opaque VM state handle forwarded to the helper callbacks below.
	const(char)[] function(void* vmState, CaptureSlotId slot) @nogc nothrow peekCapture = null; /// Returns the active captured slice for `slot`, or null if unbound.
	bool function(void* vmState, CaptureSlotId slot, size_t startByte, size_t endByte) @nogc nothrow pushCapture = null; /// Pushes a backtrackable capture span onto `slot`.
	size_t function(void* vmState) @nogc nothrow currentIndent = null; /// Returns the active top indentation column (`0` when empty).
	size_t function(void* vmState, size_t offset) @nogc nothrow columnAt = null; /// Computes the visual column at `offset` under `CompiledGrammar.indentPolicy`.
	bool function(void* vmState, FlagId flag) @nogc nothrow isFlagSet = null; /// Reports whether scoped mode `flag` is active.
}

/// Backtrack-safe context-sensitive lexical hook callback receiving a `ContextHookView`.
alias ContextHookFn = LexicalMatch function(const(char)[] source, size_t offset, void* userData, ref ContextHookView context) @nogc nothrow;

/// Registered lexical hook entry stored in a `Grammar` or `CompiledGrammar`.
struct LexicalHookEntry {
	LexicalHookFn callback = null; /// Stateless matcher function pointer (or null when `contextCallback` is set).
	ContextHookFn contextCallback = null; /// Backtrack-safe context-aware matcher function pointer (or null when `callback` is set).
	void* userData = null; /// Opaque caller pointer passed to `callback` or `contextCallback`.
	fp.string.String name; /// Owned hook name.
	TokenKind tokenKind = invalidToken; /// Default token kind when the callback leaves `tokenKind` unset.
}

/// One expression node stored in `Grammar.expressions`.
struct ExprNode {
	uint first = 0; /// Primary payload: child start index, literal index, char-class index, rule id, label id, or Pratt/hook id.
	uint second = 0; /// Secondary payload: child count, token kind, or recovery label id.
	uint third = 0; /// Tertiary payload: recovery expression id for `ExprKind.recover`.
	ExprKind kind = ExprKind.empty; /// Discriminator for the payload fields.
}

/// Slice into `charRanges` defining one character class, plus precomputed ASCII fast-path bits and O(1) Unicode property masks.
struct CharClassSpan {
	ulong[2] asciiBits = [0, 0]; /// Precomputed match bits for ASCII bytes `0 .. 127` (already accounting for `negation`).
	uint start = 0; /// First range index in `charRanges`.
	uint count = 0; /// Number of sorted `[low, high]` ranges in `charRanges`.
	ushort unicodePosMask = 0; /// Bitwise OR of `fp.string.unicode.UnicodeProperty` flags (`\p{...}`).
	ushort unicodeNegMask = 0; /// Bitwise OR of negated `fp.string.unicode.UnicodeProperty` flags (`\P{...}`).
	NegationMode negation = NegationMode.positive; /// Positive or negated match polarity.
}

/// Operator descriptor inside a Pratt expression table.
struct PrattOperator {
	uint literalIndex = uint.max; /// Index into `literals`, or `uint.max` when `operatorExpr` is used.
	ExprId operatorExpr = invalidExpr; /// Expression matching a complex operator (such as `` `ident` ``), or `invalidExpr`.
	uint operatorPc = noTarget; /// Compiled bytecode entry PC for `operatorExpr`, or `noTarget`.
	RuleId resultRuleId = invalidRule; /// Rule id wrapping the resulting CST node.
	ubyte leftPower = 0; /// Left binding power for infix and postfix operators.
	ubyte rightPower = 0; /// Right binding power for prefix and infix operators.
	OperatorKind kind = OperatorKind.infixLeft; /// Fixity and associativity.
	WordBoundaryMode boundary = WordBoundaryMode.none; /// Keyword boundary policy for literal operators.
}

/// Table describing a built-in Pratt precedence-climbing expression.
struct PrattSpec {
	RuleId ownerRule = invalidRule; /// Optional owning grammar rule (for `@extend` lookup), or `invalidRule`.
	RuleId atomRule = invalidRule; /// Rule parsing primary operands.
	RuleId triviaRule = invalidRule; /// Optional rule skipped between operands and operators, or `invalidRule`.
	uint operatorStart = 0; /// First operator index in `prattOperators`.
	uint operatorCount = 0; /// Number of operators belonging to this table.
	PrattTriviaMode triviaMode = PrattTriviaMode.explicit; /// Whether `triviaRule` is explicit or inherited from `Grammar.triviaRule`.
}

/// One inline precedence tier declared on a `PrattSpec` (stored tightest-first).
struct PrattTier {
	PrattId prattId = invalidPratt; /// Owning Pratt table id.
	fp.string.String name; /// Optional tier name for cross-file `@extend` anchoring, or empty.
}

/// Declarative tiered or `@extend` Pratt operator resolved into binding powers during `compileGrammar`.
struct PrattRuleOp {
	RuleId targetRule = invalidRule; /// Owning Pratt rule (for example `expr`).
	RuleId resultRuleId = invalidRule; /// CST rule wrapping the resulting expression node.
	uint literalIndex = uint.max; /// Interned literal index, or `uint.max` when `operatorExpr` is used.
	ExprId operatorExpr = invalidExpr; /// Complex operator PEG expression, or `invalidExpr`.
	uint tierIndex = uint.max; /// Index into `Grammar.prattTiers` when `anchor == PrattAnchorKind.inlineTier`.
	fp.string.String anchorName; /// Target tier name or operator rule name for `sameAs`, `above`, or `below`.
	OperatorKind kind = OperatorKind.infixLeft; /// Fixity and associativity.
	WordBoundaryMode boundary = WordBoundaryMode.none; /// Keyword boundary policy for literal operators.
	PrattAnchorKind anchor = PrattAnchorKind.inlineTier; /// Positioning strategy in the target Pratt ladder.
}

/// One rule declaration inside a mutable `Grammar`.
struct RuleDef {
	fp.string.String name; /// Owned rule name.
	fp.string.String actionName; /// Owned `@action(name)` identifier or optional inline dialect tag.
	fp.string.String actionSource; /// Owned verbatim inline `{ ... }` action source text, if any.
	fp.string.String expectLabel; /// Optional human-readable `@expect("...")` name for diagnostics.
	fp.string.String hookName; /// Optional deferred `@hook(name)` lexical hook name resolved during compilation.
	ExprId bodyExpr = invalidExpr; /// Root expression id of the rule body.
	LabelId recoveryLabel = invalidLabel; /// Optional rule-level recovery label.
	ExprId recoveryExpr = invalidExpr; /// Optional rule-level recovery expression.
	FlagId withFlag = invalidFlag; /// Optional scoped mode flag modified on rule entry (`@with`/`@without`).
	RuleRole role = RuleRole.syntax; /// Structural role of the rule.
	SemanticKind semanticKind = SemanticKind.none; /// Editor semantic token classification.
	DelimiterKind delimiterKind = DelimiterKind.none; /// Balanced delimiter pair, if any.
	TopLevelPolicy topLevel = TopLevelPolicy.normal; /// Whether this rule is a top-level item anchor.
	ActionKind actionKind = ActionKind.none; /// Attached semantic action kind.
	LayoutScopeKind layoutScope = LayoutScopeKind.none; /// Optional rule-level `@align` or `@indent` scope.
	FlagScopeMode flagScopeMode = FlagScopeMode.none; /// Whether `withFlag` is enabled or disabled during this rule.
}

/// Static lint warning or fatal error collected while compiling a grammar.
struct GrammarWarning {
	fp.string.String detail; /// Owned human-readable diagnostic text.
	RuleId ruleId = invalidRule; /// Rule where the warning originated.
	ExprId exprId = invalidExpr; /// Expression where the warning originated, or `invalidExpr`.
	WarningKind kind = WarningKind.prefixShadowing; /// Warning category.
}

/// Mutable grammar builder holding rules, expressions, literals, character classes, Pratt tables, and lexical hooks.
/// Release it with `scope(exit) free(grammar)`.
struct Grammar {
	fp.dynarray.DynamicArray!RuleDef rules; /// Declared rules indexed by `RuleId`.
	fp.dynarray.DynamicArray!ExprNode expressions; /// Flat pool of expression nodes indexed by `ExprId`.
	fp.dynarray.DynamicArray!ExprId children; /// Child lists for `sequence` and `choice` expressions.
	fp.dynarray.DynamicArray!(fp.string.String) literals; /// Interned literal strings.
	fp.dynarray.DynamicArray!(uint[2]) charRanges; /// Sorted inclusive `[low, high]` Unicode codepoint ranges.
	fp.dynarray.DynamicArray!CharClassSpan charClasses; /// Character class descriptors.
	fp.dynarray.DynamicArray!PrattSpec prattSpecs; /// Pratt expression tables.
	fp.dynarray.DynamicArray!PrattOperator prattOperators; /// Explicit-power Pratt operator entries.
	fp.dynarray.DynamicArray!PrattTier prattTiers; /// Inline precedence tiers declared on Pratt tables (tightest-first).
	fp.dynarray.DynamicArray!PrattRuleOp prattRuleOps; /// Declarative tiered and `@extend` Pratt operators resolved at compile time.
	fp.dynarray.DynamicArray!(fp.string.String) labels; /// Interned failure and recovery label names.
	fp.dynarray.DynamicArray!(fp.string.String) captureSlots; /// Interned capture slot names (`$name`).
	fp.dynarray.DynamicArray!(fp.string.String) fields; /// Interned CST child field names (`field:expr`).
	fp.dynarray.DynamicArray!(fp.string.String) flags; /// Interned scoped mode flag names (`@with(flag)`).
	fp.dynarray.DynamicArray!(fp.string.String) customErrors; /// Interned explicit `^fail("...")` diagnostic messages.
	fp.dynarray.DynamicArray!(fp.string.String) hookNames; /// Interned deferred `@hook(name)` names referenced by `ExprKind.namedHook`.
	fp.dynarray.DynamicArray!(fp.string.String) reservedKeywords; /// Auto-collected keywords for `<reserved>` word-boundary matching.
	fp.dynarray.DynamicArray!LexicalHookEntry hooks; /// Registered lexical hook callbacks.
	FixitSet fixits; /// Declarative `bad` -> `good` fix-it examples loaded from `.peg` or added programmatically.
	RuleId startRule = invalidRule; /// Entry rule id.
	RuleId triviaRule = invalidRule; /// Optional grammar-wide trivia rule id.
	RuleId wordContinueRule = invalidRule; /// Optional word-continuation rule set by `@word(rule)`.
	RuleId defaultSkipRule = invalidRule; /// Optional default auto-skip rule set by `@default_skip(rule)`.
	IndentPolicy indentPolicy; /// Tab and column measurement policy for layout rules.
}

/// One compiled 8-byte bytecode instruction executed by `parse.vm`.
struct Instruction {
	uint operand = 0; /// Primary 32-bit operand (PC target, rule id, literal/class/table index, or label id).
	ushort aux = 0; /// Compact 16-bit secondary operand (inline literal bytes, FIRST mask index, class index, or recovery label).
	OpCode opcode = OpCode.halt; /// Instruction opcode.
	ubyte flags = 0; /// Opcode flags.
}

/// 256-entry O(1) predictive dispatch table mapping a lead UTF-8 byte to a bytecode target PC.
struct PredictTable {
	uint[256] targets = noTarget; /// Target bytecode PC per lead byte, or `noTarget`.
	uint eofTarget = noTarget; /// Target PC at end-of-input, or `noTarget`.
}

/// Fast ASCII whitespace scanner descriptor for `@skipped` rules (`OpCode.skipTriviaFast`).
struct FastTriviaSpec {
	ulong[2] wsAsciiBits = [0, 0]; /// 128-bit ASCII bitmap for whitespace bytes scanned inline.
	ulong[2] bailoutAsciiBits = [0, 0]; /// 128-bit ASCII bitmap for comment/secondary branch starters requiring full rule execution.
	RuleId ruleId = invalidRule; /// Target trivia rule invoked on bailout and recorded on the emitted `leafTrivia` token.
	bool bailOnNonAscii = false; /// Whether a non-ASCII byte (`>= 128`) must bail out to full rule execution.
	bool hasHighAscii = false; /// Whether `wsAsciiBits[1]` or `bailoutAsciiBits[1]` has any bits set (`64 .. 127`).
}

/// Precomputed ASCII-indexed keyword rejection descriptor (`OpCode.notKeywordSet`).
struct KeywordSetSpec {
	ulong[2] firstAsciiBits = [0, 0]; /// 128-bit ASCII bitmap of keyword lead bytes.
	uint literalStart = 0; /// First index in `CompiledGrammar.keywordLiterals`.
	uint literalCount = 0; /// Number of keyword literal indices in this set.
	uint boundaryClass = noTarget; /// Optional `charClasses` index that must not immediately follow a matched keyword, or `noTarget`.
}

/// Precomputed inline ASCII scanner descriptor for simple identifier-like `@token` rules (`OpCode.matchTokenPair`).
struct TokenPairSpec {
	ulong[2] firstAsciiBits = [0, 0]; /// 128-bit ASCII bitmap for the mandatory leading byte.
	ulong[2] contAsciiBits = [0, 0]; /// 128-bit ASCII bitmap for zero-or-more continuation bytes.
	ulong[2] kwPairHashBits = [0, 0]; /// 128-bit hash bitmap of negative keyword first-two-byte pairs (`0` when unused).
	uint keywordSetIndex = noTarget; /// Optional `CompiledGrammar.keywordSets` index checked before `firstAsciiBits`, or `noTarget`.
	RuleId ruleId = invalidRule; /// Target `@token` rule invoked on fallback and recorded on the emitted `leafToken`.
	ubyte bailFirstByte = 0; /// Leading byte of optional 2-byte prefix alternative that forces fallback.
	ubyte bailSecondByte = 0; /// Second byte of optional 2-byte prefix alternative that forces fallback.
	bool hasBailTwoBytes = false; /// Whether `bailFirstByte`/`bailSecondByte` guards an earlier prefix alternative.
	ubyte kwMinLen = 0; /// Minimum byte length of any keyword in `keywordSetIndex` (`0` when unused).
}

/// Compiled rule metadata, entry point, and computed `FIRST`/`FOLLOW` sets.
struct CompiledRule {
	fp.string.String name; /// Owned rule name.
	fp.string.String actionName; /// Copied `@action(name)` identifier or optional inline dialect tag.
	fp.string.String actionSource; /// Copied verbatim inline `{ ... }` action source text, if any.
	fp.string.String expectLabel; /// Copied `@expect("...")` human-readable label, if any.
	ByteSet firstSet; /// Computed `FIRST` byte set.
	ByteSet followSet; /// Computed `FOLLOW` byte set for panic synchronization.
	uint entryPc = noTarget; /// Bytecode entry point PC.
	uint recoveryPc = noTarget; /// Optional rule-level recovery handler PC.
	uint fastTriviaIndex = noTarget; /// Index into `CompiledGrammar.fastTrivia`, or `noTarget`.
	uint singleByteTokenLit = noTarget; /// Literal index when this simple `@token` rule matches a single literal byte, or `noTarget`.
	uint tokenPairIndex = noTarget; /// Index into `CompiledGrammar.tokenPairs`, or `noTarget`.
	LabelId recoveryLabel = invalidLabel; /// Optional rule-level recovery label.
	RuleRole role = RuleRole.syntax; /// Structural role.
	SemanticKind semanticKind = SemanticKind.none; /// Semantic token classification.
	DelimiterKind delimiterKind = DelimiterKind.none; /// Balanced delimiter pair, if any.
	TopLevelPolicy topLevel = TopLevelPolicy.normal; /// Whether this rule is a top-level item.
	ActionKind actionKind = ActionKind.none; /// Attached semantic action kind.
	LayoutScopeKind layoutScope = LayoutScopeKind.none; /// Rule-level `@align` or `@indent` scope, if any.
	ubyte fastFirstByte = 0; /// Optional non-zero ASCII byte when this simple `@token` rule's first choice arm is a single literal byte.
	bool isLeafTrivia = false; /// True when this trivia rule emits one leaf trivia span (no non-inlined nested rules, or carries an explicit `semanticKind`).
	bool isPureTrivia = false; /// True when this trivia rule only references other `@skipped` or `@inline` rules and needs no wrapper CST entity.
	bool isSimpleToken = false; /// True when this `@token` rule has no action or rule-level recovery and emits a single `leafToken`.
	bool isContextDependent = false; /// True when this rule reads enclosing layout, flag, or cross-rule capture state.
}

/// Self-contained compiled grammar ready for bytecode execution by `parse.vm`.
/// Release it with `scope(exit) free(compiled)`.
struct CompiledGrammar {
	fp.dynarray.DynamicArray!Instruction code; /// Compiled bytecode stream.
	fp.dynarray.DynamicArray!CompiledRule rules; /// Compiled rule descriptors indexed by `RuleId`.
	fp.dynarray.DynamicArray!(fp.string.String) literals; /// Copied literal table.
	fp.dynarray.DynamicArray!(uint[2]) charRanges; /// Copied sorted Unicode codepoint ranges.
	fp.dynarray.DynamicArray!CharClassSpan charClasses; /// Copied character class spans.
	fp.dynarray.DynamicArray!PredictTable predictTables; /// Predictive dispatch tables for disjoint choices.
	fp.dynarray.DynamicArray!ByteSet firstMasks; /// Precomputed FIRST-byte guard masks for fast branch rejection.
	fp.dynarray.DynamicArray!FastTriviaSpec fastTrivia; /// Precomputed inline ASCII trivia scanner specs.
	fp.dynarray.DynamicArray!(ubyte[256]) fastTriviaTables; /// 256-byte trivia-class tables (`0`=stop, `1`=whitespace, `2`=bailout) parallel to `fastTrivia`.
	fp.dynarray.DynamicArray!KeywordSetSpec keywordSets; /// Precomputed negative keyword-set descriptors.
	fp.dynarray.DynamicArray!uint keywordLiterals; /// Literal indices referenced by `keywordSets`.
	fp.dynarray.DynamicArray!TokenPairSpec tokenPairs; /// Precomputed inline identifier-like `@token` scanners.
	fp.dynarray.DynamicArray!(ubyte[256]) tokenPairContTables; /// 256-byte continuation-class tables (`0`=stop, `1`=continue, `2`=non-ASCII) parallel to `tokenPairs`.
	fp.dynarray.DynamicArray!PrattSpec prattSpecs; /// Copied Pratt tables.
	fp.dynarray.DynamicArray!PrattOperator prattOperators; /// Copied Pratt operators with compiled entry PCs.
	fp.dynarray.DynamicArray!(fp.string.String) labels; /// Copied failure label names.
	fp.dynarray.DynamicArray!(fp.string.String) captureSlots; /// Copied capture slot names (`$name`).
	fp.dynarray.DynamicArray!(fp.string.String) fields; /// Copied CST child field names (`field:expr`).
	fp.dynarray.DynamicArray!(fp.string.String) flags; /// Copied scoped mode flag names.
	fp.dynarray.DynamicArray!(fp.string.String) customErrors; /// Copied explicit `^fail("...")` diagnostic messages.
	fp.dynarray.DynamicArray!LexicalHookEntry hooks; /// Copied lexical hooks.
	fp.dynarray.DynamicArray!GrammarWarning warnings; /// Static lint warnings and compile errors.
	RuleId startRule = invalidRule; /// Entry rule id.
	RuleId triviaRule = invalidRule; /// Optional trivia rule id.
	IndentPolicy indentPolicy; /// Copied indentation measurement policy.
	bool usesContextState = false; /// True if the compiled bytecode uses captures, backreferences, layout ops, mode flags, or context hooks.
	bool hasFields = false; /// True if the compiled bytecode emits CST child field labels.
	bool ok = false; /// True if compilation succeeded with no fatal errors or allocation refusals.
}


// --- lifecycle ---------------------------------------------------------------

/// Releases every array and owned string held by `grammar`, leaving it empty.
///
/// Params:
///   grammar = Grammar to release.
///
/// Examples:
/// ---
/// Grammar grammar;
/// assert(addRule(grammar, "start") == 0);
/// free(grammar);
/// assert(fp.dynarray.size(grammar.rules) == 0);
/// ---
void free(ref Grammar grammar) @trusted {
	fp.dynarray.free(grammar.rules);
	fp.dynarray.free(grammar.expressions);
	fp.dynarray.free(grammar.children);
	fp.dynarray.free(grammar.literals);
	fp.dynarray.free(grammar.charRanges);
	fp.dynarray.free(grammar.charClasses);
	fp.dynarray.free(grammar.prattSpecs);
	fp.dynarray.free(grammar.prattOperators);
	fp.dynarray.free(grammar.prattTiers);
	fp.dynarray.free(grammar.prattRuleOps);
	fp.dynarray.free(grammar.labels);
	fp.dynarray.free(grammar.captureSlots);
	fp.dynarray.free(grammar.fields);
	fp.dynarray.free(grammar.flags);
	fp.dynarray.free(grammar.customErrors);
	fp.dynarray.free(grammar.hookNames);
	fp.dynarray.free(grammar.reservedKeywords);
	fp.dynarray.free(grammar.hooks);
	free(grammar.fixits);
	grammar = Grammar.init;

	assert(fp.dynarray.size(grammar.rules) == 0, "grammar rules released");
}

/// Releases all examples owned by `set`, leaving it empty.
///
/// Params:
///   set = Fix-it set to release.
///
/// Examples:
/// ---
/// FixitSet set;
/// assert(addFixitExample(set, "E1", "bad syntax", "Fix", "a", "b") == 0);
/// free(set);
/// assert(fp.dynarray.size(set.examples) == 0);
/// ---
void free(ref FixitSet set) {
	fp.dynarray.free(set.examples);
	set = FixitSet.init;

	assert(fp.dynarray.size(set.examples) == 0, "fixit set emptied after free");
}

/// Releases every array and owned string held by `compiled`, leaving it empty.
///
/// Params:
///   compiled = Compiled grammar to release.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "start");
/// setRuleBody(grammar, rule, exprLiteral(grammar, "ok"));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// free(compiled);
/// assert(!compiled.ok);
/// ---
void free(ref CompiledGrammar compiled) @trusted {
	fp.dynarray.free(compiled.code);
	fp.dynarray.free(compiled.rules);
	fp.dynarray.free(compiled.literals);
	fp.dynarray.free(compiled.charRanges);
	fp.dynarray.free(compiled.charClasses);
	fp.dynarray.free(compiled.predictTables);
	fp.dynarray.free(compiled.firstMasks);
	fp.dynarray.free(compiled.fastTrivia);
	fp.dynarray.free(compiled.fastTriviaTables);
	fp.dynarray.free(compiled.keywordSets);
	fp.dynarray.free(compiled.keywordLiterals);
	fp.dynarray.free(compiled.tokenPairs);
	fp.dynarray.free(compiled.tokenPairContTables);
	fp.dynarray.free(compiled.prattSpecs);
	fp.dynarray.free(compiled.prattOperators);
	fp.dynarray.free(compiled.labels);
	fp.dynarray.free(compiled.captureSlots);
	fp.dynarray.free(compiled.fields);
	fp.dynarray.free(compiled.flags);
	fp.dynarray.free(compiled.customErrors);
	fp.dynarray.free(compiled.hooks);
	fp.dynarray.free(compiled.warnings);
	compiled = CompiledGrammar.init;

	assert(!compiled.ok, "compiled grammar reset after free");
}


// --- ByteSet operations ------------------------------------------------------

/// Inserts `value` into `set`.
///
/// Params:
///   set = Target byte set.
///   value = Byte value to insert.
///
/// Examples:
/// ---
/// ByteSet set;
/// byteSetAdd(set, 'a');
/// assert(byteSetContains(set, 'a'));
/// assert(!byteSetContains(set, 'b'));
/// ---
void byteSetAdd(ref ByteSet set, ubyte value) {
	set.bits[value >> 6] |= 1UL << (value & 63);
}

/// Inserts every byte in the inclusive range `[low, high]` into `set`.
///
/// Params:
///   set = Target byte set.
///   low = Lowest byte in the range.
///   high = Highest byte in the range (must satisfy `low <= high`).
///
/// Examples:
/// ---
/// ByteSet set;
/// byteSetAddRange(set, '0', '9');
/// assert(byteSetContains(set, '5'));
/// assert(!byteSetContains(set, 'a'));
/// ---
void byteSetAddRange(ref ByteSet set, ubyte low, ubyte high) {
	assert(low <= high, "byte range low does not exceed high");

	foreach (value; cast(uint) low .. cast(uint) high + 1)
		byteSetAdd(set, cast(ubyte) value);
}

/// Reports whether `value` belongs to `set`.
///
/// Params:
///   set = Byte set to inspect.
///   value = Byte value to test.
///
/// Returns: True if `value` is present in `set`.
///
/// Examples:
/// ---
/// ByteSet set;
/// byteSetAdd(set, 'x');
/// assert(byteSetContains(set, 'x'));
/// ---
bool byteSetContains(const ByteSet set, ubyte value) {
	return (set.bits[value >> 6] & (1UL << (value & 63))) != 0;
}

/// Adds every byte from `other` into `target` (ignoring `nullable`), reporting whether `target` grew.
///
/// Params:
///   target = Destination byte set.
///   other = Source byte set whose bytes and EOF bit are merged in.
///
/// Returns: True if any new bit or `matchesEof` was added to `target`.
///
/// Examples:
/// ---
/// ByteSet first;
/// ByteSet second;
/// byteSetAdd(second, 'z');
/// assert(byteSetUnionBytes(first, second));
/// assert(!byteSetUnionBytes(first, second));
/// ---
bool byteSetUnionBytes(ref ByteSet target, const ByteSet other) {
	bool changed = false;
	foreach (i; 0 .. 4) {
		immutable merged = target.bits[i] | other.bits[i];
		if (merged != target.bits[i]) {
			target.bits[i] = merged;
			changed = true;
		}
	}
	if (other.matchesEof && !target.matchesEof) {
		target.matchesEof = true;
		changed = true;
	}
	return changed;
}

/// Reports whether `first` and `second` share any byte or EOF membership.
///
/// Params:
///   first = First byte set.
///   second = Second byte set.
///
/// Returns: True if the two sets overlap.
///
/// Examples:
/// ---
/// ByteSet alpha;
/// ByteSet digits;
/// byteSetAddRange(alpha, 'a', 'z');
/// byteSetAddRange(digits, '0', '9');
/// assert(!byteSetIntersects(alpha, digits));
/// ---
bool byteSetIntersects(const ByteSet first, const ByteSet second) {
	foreach (i; 0 .. 4)
		if ((first.bits[i] & second.bits[i]) != 0) return true;
	return first.matchesEof && second.matchesEof;
}

/// Reports whether `set` contains no bytes and does not match EOF.
///
/// Params:
///   set = Byte set to inspect.
///
/// Returns: True if `set` has no byte bits and `matchesEof` is false.
///
/// Examples:
/// ---
/// ByteSet empty;
/// assert(byteSetEmpty(empty));
/// byteSetAdd(empty, '!');
/// assert(!byteSetEmpty(empty));
/// ---
bool byteSetEmpty(const ByteSet set) {
	return set.bits[0] == 0 && set.bits[1] == 0 && set.bits[2] == 0 && set.bits[3] == 0 && !set.matchesEof;
}


// --- built-in lexical hooks --------------------------------------------------

/// Lexical hook matching a balanced multi-quote raw string (`"""..."""`, `""""...""""`, and longer runs of `"`).
/// The closing delimiter must contain the exact run length of quotes that opened the literal.
///
/// Params:
///   source = Full UTF-8 input slice.
///   offset = Byte offset where the raw string may begin.
///   userData = Unused opaque hook pointer.
///
/// Returns: `LexicalMatch` describing the matched raw string, or `matched = false` if no balanced raw string starts at `offset`.
///
/// Examples:
/// ---
/// immutable text = `""""hello """ world"""" tail`;
/// immutable matched = matchMultiQuoteRawString(text, 0, null);
/// assert(matched.matched);
/// assert(text[0 .. matched.endOffset] == `""""hello """ world""""`);
/// ---
LexicalMatch matchMultiQuoteRawString(const(char)[] source, size_t offset, void* userData) {
	cast(void) userData;
	if (offset + 6 > source.length) return LexicalMatch.init;
	size_t quotes = 0;
	while (offset + quotes < source.length && source[offset + quotes] == '"')
		++quotes;
	if (quotes < 3) return LexicalMatch.init;

	size_t cursor = offset + quotes;
	while (cursor < source.length) {
		if (source[cursor] != '"') {
			++cursor;
			continue;
		}
		size_t run = 0;
		while (cursor + run < source.length && source[cursor + run] == '"')
			++run;
		if (run == quotes) return LexicalMatch(cursor + run, invalidToken, true);
		cursor += run;
	}
	return LexicalMatch.init;
}


// --- grammar building --------------------------------------------------------

/// Returns the `RuleId` of rule `name`, creating a new empty rule if it does not yet exist.
/// Returns `invalidRule` if allocation is refused or `maxRuleCount` is reached.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty rule name.
///
/// Returns: Existing or newly allocated `RuleId`, or `invalidRule` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable first = addRule(grammar, "item");
/// assert(first != invalidRule);
/// assert(addRule(grammar, "item") == first);
/// ---
RuleId addRule(ref Grammar grammar, const(char)[] name) @trusted {
	assert(name.length > 0, "rule name must not be empty");
	assert(validateInvariants(grammar), "grammar invariants hold before addRule");

	immutable existing = findRule(grammar, name);
	if (existing != invalidRule) return existing;
	if (fp.dynarray.size(grammar.rules) >= maxRuleCount) return invalidRule;

	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(name);
	if (copied.isNull) return invalidRule;
	RuleDef entry;
	entry.name = copied.get;
	if (!fp.dynarray.pushBack(grammar.rules, entry)) return invalidRule;
	immutable created = cast(RuleId)(fp.dynarray.size(grammar.rules) - 1);

	assert(validateInvariants(grammar), "grammar invariants hold after addRule");
	return created;
}

/// Looks up rule `name` in `grammar`, returning `invalidRule` if absent.
///
/// Params:
///   grammar = Grammar to inspect.
///   name = Rule name to search for.
///
/// Returns: Matching `RuleId`, or `invalidRule`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(findRule(grammar, "missing") == invalidRule);
/// immutable created = addRule(grammar, "expr");
/// assert(findRule(grammar, "expr") == created);
/// ---
RuleId findRule(ref const Grammar grammar, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules))
		if (fp.string.equal(grammar.rules[i].name, name)) return cast(RuleId) i;
	return invalidRule;
}

/// Looks up rule `name` in `compiled`, returning `invalidRule` if absent.
///
/// Params:
///   compiled = Compiled grammar to inspect.
///   name = Rule name to search for.
///
/// Returns: Matching `RuleId`, or `invalidRule`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "main");
/// setRuleBody(grammar, rule, exprLiteral(grammar, "a"));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// scope(exit) free(compiled);
/// assert(findCompiledRule(compiled, "main") == rule);
/// ---
RuleId findCompiledRule(ref const CompiledGrammar compiled, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.rules))
		if (fp.string.equal(compiled.rules[i].name, name)) return cast(RuleId) i;
	return invalidRule;
}

/// Assigns the body expression of `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   bodyExpr = Valid expression id belonging to `grammar`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "word");
/// setRuleBody(grammar, rule, exprLiteral(grammar, "hi"));
/// assert(grammar.rules[rule].bodyExpr != invalidExpr);
/// ---
void setRuleBody(ref Grammar grammar, RuleId ruleId, ExprId bodyExpr) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");
	assert(bodyExpr < fp.dynarray.size(grammar.expressions), "bodyExpr exists in grammar");

	grammar.rules[ruleId].bodyExpr = bodyExpr;
}

/// Sets the entry rule parsed by default when running `grammar`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "program");
/// setStartRule(grammar, rule);
/// assert(grammar.startRule == rule);
/// ---
void setStartRule(ref Grammar grammar, RuleId ruleId) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "start ruleId exists in grammar");

	grammar.startRule = ruleId;
}

/// Designates `ruleId` as the grammar-wide trivia rule and marks its role as `RuleRole.trivia`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing trivia rule id.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable trivia = addRule(grammar, "ws");
/// setTriviaRule(grammar, trivia);
/// assert(grammar.triviaRule == trivia);
/// ---
void setTriviaRule(ref Grammar grammar, RuleId ruleId) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "trivia ruleId exists in grammar");

	grammar.triviaRule = ruleId;
	grammar.rules[ruleId].role = RuleRole.trivia;
}

/// Sets the structural role of `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   role = New `RuleRole`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable comment = addRule(grammar, "LineComment");
/// setRuleRole(grammar, comment, RuleRole.trivia);
/// assert(grammar.rules[comment].role == RuleRole.trivia);
/// ---
void setRuleRole(ref Grammar grammar, RuleId ruleId, RuleRole role) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	grammar.rules[ruleId].role = role;
}

/// Sets the editor semantic token classification of `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   semanticKind = New `SemanticKind`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable ident = addRule(grammar, "Identifier");
/// setRuleSemantic(grammar, ident, SemanticKind.identifier);
/// assert(grammar.rules[ident].semanticKind == SemanticKind.identifier);
/// ---
void setRuleSemantic(ref Grammar grammar, RuleId ruleId, SemanticKind semanticKind) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	grammar.rules[ruleId].semanticKind = semanticKind;
}

/// Marks `ruleId` as a balanced delimiter rule for incremental anchors and folding ranges.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   delimiterKind = Delimiter pair kind.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable block = addRule(grammar, "Block");
/// setRuleDelimiter(grammar, block, DelimiterKind.braces);
/// assert(grammar.rules[block].delimiterKind == DelimiterKind.braces);
/// ---
void setRuleDelimiter(ref Grammar grammar, RuleId ruleId, DelimiterKind delimiterKind) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	grammar.rules[ruleId].delimiterKind = delimiterKind;
}

/// Marks whether `ruleId` is a top-level item anchor for incremental reparsing.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   policy = Top-level anchor policy.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable item = addRule(grammar, "assignment");
/// setRuleTopLevel(grammar, item, TopLevelPolicy.topLevelItem);
/// assert(grammar.rules[item].topLevel == TopLevelPolicy.topLevelItem);
/// ---
void setRuleTopLevel(ref Grammar grammar, RuleId ruleId, TopLevelPolicy policy) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	grammar.rules[ruleId].topLevel = policy;
}

/// Attaches a named semantic action hook (`@action(name)`) to `ruleId`, or clears it when `actionName` is empty.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   actionName = Action name to resolve at dispatch time, or empty to clear.
///
/// Returns: True on success, or false on allocation refusal (leaving the rule unchanged).
///
/// Examples:
/// ---
/// static import fp.string;
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "add");
/// assert(setRuleAction(grammar, rule, "evalAdd"));
/// assert(grammar.rules[rule].actionKind == ActionKind.named);
/// assert(fp.string.equal(grammar.rules[rule].actionName, "evalAdd"));
/// ---
bool setRuleAction(ref Grammar grammar, RuleId ruleId, const(char)[] actionName) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	if (actionName.length == 0) {
		fp.string.free(grammar.rules[ruleId].actionName);
		fp.string.free(grammar.rules[ruleId].actionSource);
		grammar.rules[ruleId].actionKind = ActionKind.none;
		return true;
	}
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(actionName);
	if (copied.isNull) return false;
	fp.string.free(grammar.rules[ruleId].actionName);
	fp.string.free(grammar.rules[ruleId].actionSource);
	grammar.rules[ruleId].actionName = copied.get;
	grammar.rules[ruleId].actionKind = ActionKind.named;
	return true;
}

/// Attaches a verbatim inline action source block (`{ ... }`) and optional dialect tag to `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   actionSource = Raw inline action source payload stored verbatim for an external runtime or JIT compiler.
///   dialectTag = Optional `@action(tag)` label naming the inline dialect or runtime (may be empty).
///
/// Returns: True on success, or false on allocation refusal (leaving the rule unchanged).
///
/// Examples:
/// ---
/// static import fp.string;
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "add");
/// assert(setRuleInlineAction(grammar, rule, "lhs + rhs", "doir"));
/// assert(grammar.rules[rule].actionKind == ActionKind.inlineSource);
/// assert(fp.string.equal(grammar.rules[rule].actionName, "doir"));
/// assert(fp.string.equal(grammar.rules[rule].actionSource, "lhs + rhs"));
/// ---
bool setRuleInlineAction(ref Grammar grammar, RuleId ruleId, const(char)[] actionSource, const(char)[] dialectTag = null) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	std.typecons.Nullable!(fp.string.String) copiedSource;
	copiedSource = fp.string.clone(actionSource);
	if (copiedSource.isNull) return false;
	fp.string.String nextName;
	if (dialectTag.length > 0) {
		std.typecons.Nullable!(fp.string.String) copiedTag;
		copiedTag = fp.string.clone(dialectTag);
		if (copiedTag.isNull) {
			fp.string.free(copiedSource.get);
			return false;
		}
		nextName = copiedTag.get;
	}
	fp.string.free(grammar.rules[ruleId].actionName);
	fp.string.free(grammar.rules[ruleId].actionSource);
	grammar.rules[ruleId].actionName = nextName;
	grammar.rules[ruleId].actionSource = copiedSource.get;
	grammar.rules[ruleId].actionKind = ActionKind.inlineSource;
	return true;
}

/// Attaches a rule-level recovery handler to `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   label = Failure label caught by this rule, or `invalidLabel` for any committed failure.
///   recoveryExpr = Expression executed when recovering.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "stmt");
/// immutable label = internLabel(grammar, "bad_stmt");
/// setRuleRecovery(grammar, rule, label, exprEmpty(grammar));
/// assert(grammar.rules[rule].recoveryLabel == label);
/// ---
void setRuleRecovery(ref Grammar grammar, RuleId ruleId, LabelId label, ExprId recoveryExpr) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");
	assert(label == invalidLabel || label < fp.dynarray.size(grammar.labels), "recovery label exists");
	assert(recoveryExpr < fp.dynarray.size(grammar.expressions), "recovery expression exists");

	grammar.rules[ruleId].recoveryLabel = label;
	grammar.rules[ruleId].recoveryExpr = recoveryExpr;
}

/// Interns a failure or recovery label name, returning its `LabelId` or `invalidLabel` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty label name.
///
/// Returns: Existing or newly allocated `LabelId`, or `invalidLabel` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable label = internLabel(grammar, "expected_rparen");
/// assert(label != invalidLabel);
/// assert(internLabel(grammar, "expected_rparen") == label);
/// ---
LabelId internLabel(ref Grammar grammar, const(char)[] name) @trusted {
	assert(name.length > 0, "label name must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.labels))
		if (fp.string.equal(grammar.labels[i], name)) return cast(LabelId) i;
	if (fp.dynarray.size(grammar.labels) >= maxLabelCount) return invalidLabel;
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(name);
	if (copied.isNull) return invalidLabel;
	fp.string.String labelName = copied.get;
	if (!fp.dynarray.pushBack(grammar.labels, labelName)) return invalidLabel;
	return cast(LabelId)(fp.dynarray.size(grammar.labels) - 1);
}

/// Interns a named capture slot (`$name`), returning its `CaptureSlotId` or `invalidCaptureSlot` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty capture slot name without leading `$`.
///
/// Returns: Existing or newly allocated `CaptureSlotId`, or `invalidCaptureSlot` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable slot = internCaptureSlot(grammar, "quote");
/// assert(slot != invalidCaptureSlot);
/// assert(internCaptureSlot(grammar, "quote") == slot);
/// ---
CaptureSlotId internCaptureSlot(ref Grammar grammar, const(char)[] name) @trusted {
	assert(name.length > 0, "capture slot name must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.captureSlots))
		if (fp.string.equal(grammar.captureSlots[i], name)) return cast(CaptureSlotId) i;
	if (fp.dynarray.size(grammar.captureSlots) >= maxCaptureSlots) return invalidCaptureSlot;
	fp.string.String copied;
	if (!cloneStringField(copied, name)) return invalidCaptureSlot;
	if (!fp.dynarray.pushBack(grammar.captureSlots, copied)) return invalidCaptureSlot;
	return cast(CaptureSlotId)(fp.dynarray.size(grammar.captureSlots) - 1);
}

/// Looks up capture slot `name` in `compiled`, returning `invalidCaptureSlot` if absent.
///
/// Params:
///   compiled = Compiled grammar to inspect.
///   name = Capture slot name without leading `$`.
///
/// Returns: Matching `CaptureSlotId`, or `invalidCaptureSlot`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable slot = internCaptureSlot(grammar, "q");
/// immutable rule = addRule(grammar, "r");
/// setRuleBody(grammar, rule, exprCapture(grammar, exprLiteral(grammar, "a"), slot));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// scope(exit) free(compiled);
/// assert(findCompiledCaptureSlot(compiled, "q") == slot);
/// ---
CaptureSlotId findCompiledCaptureSlot(ref const CompiledGrammar compiled, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.captureSlots))
		if (fp.string.equal(compiled.captureSlots[i], name)) return cast(CaptureSlotId) i;
	return invalidCaptureSlot;
}

/// Interns a named CST child field (`field:expr`), returning its `FieldId` or `invalidField` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty field name.
///
/// Returns: Existing or newly allocated `FieldId`, or `invalidField` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable field = internField(grammar, "cond");
/// assert(field != invalidField);
/// assert(internField(grammar, "cond") == field);
/// ---
FieldId internField(ref Grammar grammar, const(char)[] name) @trusted {
	assert(name.length > 0, "field name must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.fields))
		if (fp.string.equal(grammar.fields[i], name)) return cast(FieldId) i;
	if (fp.dynarray.size(grammar.fields) >= maxFieldCount) return invalidField;
	fp.string.String copied;
	if (!cloneStringField(copied, name)) return invalidField;
	if (!fp.dynarray.pushBack(grammar.fields, copied)) return invalidField;
	return cast(FieldId)(fp.dynarray.size(grammar.fields) - 1);
}

/// Looks up CST field `name` in `compiled`, returning `invalidField` if absent.
///
/// Params:
///   compiled = Compiled grammar to inspect.
///   name = Field name to search for.
///
/// Returns: Matching `FieldId`, or `invalidField`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable field = internField(grammar, "lhs");
/// immutable rule = addRule(grammar, "r");
/// setRuleBody(grammar, rule, exprField(grammar, exprLiteral(grammar, "a"), field));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// scope(exit) free(compiled);
/// assert(findCompiledField(compiled, "lhs") == field);
/// ---
FieldId findCompiledField(ref const CompiledGrammar compiled, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.fields))
		if (fp.string.equal(compiled.fields[i], name)) return cast(FieldId) i;
	return invalidField;
}

/// Interns a scoped mode flag (`@with(flag)`), returning its `FlagId` or `invalidFlag` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty flag name.
///
/// Returns: Existing or newly allocated `FlagId`, or `invalidFlag` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable flag = internFlag(grammar, "free_layout");
/// assert(flag != invalidFlag);
/// assert(internFlag(grammar, "free_layout") == flag);
/// ---
FlagId internFlag(ref Grammar grammar, const(char)[] name) @trusted {
	assert(name.length > 0, "flag name must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.flags))
		if (fp.string.equal(grammar.flags[i], name)) return cast(FlagId) i;
	if (fp.dynarray.size(grammar.flags) >= maxFlagCount) return invalidFlag;
	fp.string.String copied;
	if (!cloneStringField(copied, name)) return invalidFlag;
	if (!fp.dynarray.pushBack(grammar.flags, copied)) return invalidFlag;
	return cast(FlagId)(fp.dynarray.size(grammar.flags) - 1);
}

/// Looks up scoped mode flag `name` in `compiled`, returning `invalidFlag` if absent.
///
/// Params:
///   compiled = Compiled grammar to inspect.
///   name = Flag name to search for.
///
/// Returns: Matching `FlagId`, or `invalidFlag`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable flag = internFlag(grammar, "paren");
/// immutable rule = addRule(grammar, "r");
/// setRuleBody(grammar, rule, exprLiteral(grammar, "a"));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// scope(exit) free(compiled);
/// assert(findCompiledFlag(compiled, "paren") == flag);
/// ---
FlagId findCompiledFlag(ref const CompiledGrammar compiled, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.flags))
		if (fp.string.equal(compiled.flags[i], name)) return cast(FlagId) i;
	return invalidFlag;
}

/// Interns an explicit `^fail("...")` error message, returning its index or `uint.max` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   message = Non-empty diagnostic message.
///
/// Returns: Index into `grammar.customErrors`, or `uint.max` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable idx = internCustomError(grammar, "use 0o for octal");
/// assert(idx == 0);
/// assert(internCustomError(grammar, "use 0o for octal") == 0);
/// ---
uint internCustomError(ref Grammar grammar, const(char)[] message) @trusted {
	assert(message.length > 0, "custom error message must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.customErrors))
		if (fp.string.equal(grammar.customErrors[i], message)) return cast(uint) i;
	fp.string.String copied;
	if (!cloneStringField(copied, message)) return uint.max;
	if (!fp.dynarray.pushBack(grammar.customErrors, copied)) return uint.max;
	return cast(uint)(fp.dynarray.size(grammar.customErrors) - 1);
}

/// Registers `keyword` in `grammar.reservedKeywords` for `<reserved>` matching.
///
/// Params:
///   grammar = Target grammar.
///   keyword = Non-empty keyword text.
///
/// Returns: True on success (or if already present), or false on allocation refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(addReservedKeyword(grammar, "return"));
/// assert(addReservedKeyword(grammar, "return"));
/// assert(fp.dynarray.size(grammar.reservedKeywords) == 1);
/// ---
bool addReservedKeyword(ref Grammar grammar, const(char)[] keyword) @trusted {
	assert(keyword.length > 0, "reserved keyword must not be empty");

	foreach (i; 0 .. fp.dynarray.size(grammar.reservedKeywords))
		if (fp.string.equal(grammar.reservedKeywords[i], keyword)) return true;
	fp.string.String copied;
	if (!cloneStringField(copied, keyword)) return false;
	return fp.dynarray.pushBack(grammar.reservedKeywords, copied);
}

/// Sets the grammar-wide identifier-continuation rule used for keyword word boundaries (`@word(rule)`).
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id matching one identifier continuation character.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable cont = addRule(grammar, "IdentCont");
/// setWordContinueRule(grammar, cont);
/// assert(grammar.wordContinueRule == cont);
/// ---
void setWordContinueRule(ref Grammar grammar, RuleId ruleId) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "wordContinueRule exists in grammar");

	grammar.wordContinueRule = ruleId;
}

/// Sets the grammar-wide indentation tab measurement policy (`@indent_policy(...)`).
///
/// Params:
///   grammar = Target grammar.
///   policy = Tab and column measurement policy.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// setIndentPolicy(grammar, IndentPolicy(TabPolicy.tabstop, 4));
/// assert(grammar.indentPolicy.tabWidth == 4);
/// ---
void setIndentPolicy(ref Grammar grammar, IndentPolicy policy) {
	grammar.indentPolicy = policy;
}

/// Attaches a human-readable `@expect("...")` label to `ruleId` for syntax diagnostics, or clears it when empty.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   expectLabel = Human-readable description, or empty to clear.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "hex");
/// assert(setRuleExpect(grammar, rule, "hexadecimal digit"));
/// assert(fp.string.equal(grammar.rules[rule].expectLabel, "hexadecimal digit"));
/// ---
bool setRuleExpect(ref Grammar grammar, RuleId ruleId, const(char)[] expectLabel) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	if (expectLabel.length == 0) {
		fp.string.free(grammar.rules[ruleId].expectLabel);
		return true;
	}
	fp.string.String copied;
	if (!cloneStringField(copied, expectLabel)) return false;
	fp.string.free(grammar.rules[ruleId].expectLabel);
	grammar.rules[ruleId].expectLabel = copied;
	return true;
}

/// Binds `ruleId` declaratively to a deferred `@hook(name)` lexical hook resolved during `compileGrammar`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   hookName = Non-empty hook name registered before `compileGrammar`, or empty to clear.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "raw");
/// assert(setRuleHookName(grammar, rule, "raw_string"));
/// assert(fp.string.equal(grammar.rules[rule].hookName, "raw_string"));
/// ---
bool setRuleHookName(ref Grammar grammar, RuleId ruleId, const(char)[] hookName) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	if (hookName.length == 0) {
		fp.string.free(grammar.rules[ruleId].hookName);
		return true;
	}
	fp.string.String copied;
	if (!cloneStringField(copied, hookName)) return false;
	fp.string.free(grammar.rules[ruleId].hookName);
	grammar.rules[ruleId].hookName = copied;
	return true;
}

/// Sets the rule-level layout scope policy (`@align` or `@indent`) on `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   scopeKind = Layout scope policy.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "suite");
/// setRuleLayoutScope(grammar, rule, LayoutScopeKind.indent);
/// assert(grammar.rules[rule].layoutScope == LayoutScopeKind.indent);
/// ---
void setRuleLayoutScope(ref Grammar grammar, RuleId ruleId, LayoutScopeKind scopeKind) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	grammar.rules[ruleId].layoutScope = scopeKind;
}

/// Configures a rule-level scoped mode flag (`@with(flag)` or `@without(flag)`) on `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Existing rule id.
///   flagId = Interned `FlagId`, or `invalidFlag` when clearing.
///   mode = Whether to enable, disable, or leave the flag unchanged.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "paren");
/// immutable flag = internFlag(grammar, "free_layout");
/// setRuleFlagScope(grammar, rule, flag, FlagScopeMode.enable);
/// assert(grammar.rules[rule].withFlag == flag);
/// ---
void setRuleFlagScope(ref Grammar grammar, RuleId ruleId, FlagId flagId, FlagScopeMode mode) @trusted {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");
	assert(mode == FlagScopeMode.none || flagId < fp.dynarray.size(grammar.flags), "flagId exists when mode is active");

	grammar.rules[ruleId].withFlag = flagId;
	grammar.rules[ruleId].flagScopeMode = mode;
}

/// Registers a context-sensitive lexical hook callback and returns its `HookId`, or `noHook` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty hook name.
///   callback = Non-null matcher function pointer.
///   userData = Opaque pointer forwarded to `callback`.
///   tokenKind = Default token kind when `callback` leaves it unset.
///
/// Returns: Registered `HookId`, or `noHook` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable hook = registerLexicalHook(grammar, "raw_string", &matchMultiQuoteRawString, null, 1);
/// assert(hook != noHook);
/// ---
HookId registerLexicalHook(ref Grammar grammar, const(char)[] name, LexicalHookFn callback, void* userData = null, TokenKind tokenKind = invalidToken) @trusted {
	assert(name.length > 0, "hook name must not be empty");
	assert(callback !is null, "lexical hook callback must not be null");

	foreach (i; 0 .. fp.dynarray.size(grammar.hooks)) {
		if (fp.string.equal(grammar.hooks[i].name, name)) {
			grammar.hooks[i].callback = callback;
			grammar.hooks[i].contextCallback = null;
			grammar.hooks[i].userData = userData;
			grammar.hooks[i].tokenKind = tokenKind;
			return cast(HookId) i;
		}
	}
	if (fp.dynarray.size(grammar.hooks) >= noHook) return noHook;
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(name);
	if (copied.isNull) return noHook;
	LexicalHookEntry entry;
	entry.callback = callback;
	entry.userData = userData;
	entry.name = copied.get;
	entry.tokenKind = tokenKind;
	if (!fp.dynarray.pushBack(grammar.hooks, entry)) return noHook;
	return cast(HookId)(fp.dynarray.size(grammar.hooks) - 1);
}

/// Registers a backtrack-safe context-aware lexical hook callback and returns its `HookId`, or `noHook` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   name = Non-empty hook name.
///   callback = Non-null `ContextHookFn` matcher pointer.
///   userData = Opaque pointer forwarded to `callback`.
///   tokenKind = Default token kind when `callback` leaves it unset.
///
/// Returns: Registered `HookId`, or `noHook` on refusal.
///
/// Examples:
/// ---
/// static LexicalMatch matchAnyHook(const(char)[] source, size_t offset, void* userData, ref ContextHookView context) @nogc nothrow {
/// 	cast(void) userData;
/// 	cast(void) context;
/// 	return offset < source.length ? LexicalMatch(offset + 1, invalidToken, true) : LexicalMatch.init;
/// }
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable hook = registerContextHook(grammar, "ctx_hook", &matchAnyHook);
/// assert(hook != noHook);
/// ---
HookId registerContextHook(ref Grammar grammar, const(char)[] name, ContextHookFn callback, void* userData = null, TokenKind tokenKind = invalidToken) @trusted {
	assert(name.length > 0, "hook name must not be empty");
	assert(callback !is null, "context hook callback must not be null");

	foreach (i; 0 .. fp.dynarray.size(grammar.hooks)) {
		if (fp.string.equal(grammar.hooks[i].name, name)) {
			grammar.hooks[i].callback = null;
			grammar.hooks[i].contextCallback = callback;
			grammar.hooks[i].userData = userData;
			grammar.hooks[i].tokenKind = tokenKind;
			return cast(HookId) i;
		}
	}
	if (fp.dynarray.size(grammar.hooks) >= noHook) return noHook;
	fp.string.String copied;
	if (!cloneStringField(copied, name)) return noHook;
	LexicalHookEntry entry;
	entry.contextCallback = callback;
	entry.userData = userData;
	entry.name = copied;
	entry.tokenKind = tokenKind;
	if (!fp.dynarray.pushBack(grammar.hooks, entry)) return noHook;
	return cast(HookId)(fp.dynarray.size(grammar.hooks) - 1);
}

/// Replaces the body of rule `ruleName` with an `ExprKind.lexicalHook` calling `hookId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleName = Existing rule name to bind.
///   hookId = Registered lexical hook id.
///
/// Returns: True if the rule existed and its body was updated, or false on missing rule or refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "RawString");
/// immutable hook = registerLexicalHook(grammar, "raw", &matchMultiQuoteRawString);
/// assert(bindRuleToHook(grammar, "RawString", hook));
/// assert(grammar.rules[rule].bodyExpr != invalidExpr);
/// ---
bool bindRuleToHook(ref Grammar grammar, const(char)[] ruleName, HookId hookId) @trusted {
	assert(hookId < fp.dynarray.size(grammar.hooks), "hookId exists in grammar");

	immutable ruleId = findRule(grammar, ruleName);
	if (ruleId == invalidRule) return false;
	immutable hookExpr = exprLexicalHook(grammar, hookId);
	if (hookExpr == invalidExpr) return false;
	grammar.rules[ruleId].bodyExpr = hookExpr;
	return true;
}

/// Adds a Pratt precedence-climbing table with primary operand rule `atomRule` and optional `triviaRule`.
///
/// Params:
///   grammar = Target grammar.
///   atomRule = Rule parsing primary expressions.
///   triviaRule = Optional trivia rule skipped around operators, or `invalidRule`.
///   ownerRule = Optional owning grammar rule id (for cross-file `@extend` lookup), or `invalidRule`.
///   triviaMode = Whether `triviaRule` is explicit or inherited from `Grammar.triviaRule` at compile time.
///
/// Returns: New `PrattId`, or `invalidPratt` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable atom = addRule(grammar, "atom");
/// immutable table = addPrattSpec(grammar, atom);
/// assert(table != invalidPratt);
/// ---
PrattId addPrattSpec(ref Grammar grammar, RuleId atomRule, RuleId triviaRule = invalidRule, RuleId ownerRule = invalidRule, PrattTriviaMode triviaMode = PrattTriviaMode.explicit) @trusted {
	assert(atomRule < fp.dynarray.size(grammar.rules), "atomRule exists in grammar");
	assert(triviaRule == invalidRule || triviaRule < fp.dynarray.size(grammar.rules), "triviaRule exists or is invalid");
	assert(ownerRule == invalidRule || ownerRule < fp.dynarray.size(grammar.rules), "ownerRule exists or is invalid");

	if (fp.dynarray.size(grammar.prattSpecs) >= invalidPratt) return invalidPratt;
	PrattSpec spec;
	spec.ownerRule = ownerRule;
	spec.atomRule = atomRule;
	spec.triviaRule = triviaRule;
	spec.operatorStart = cast(uint) fp.dynarray.size(grammar.prattOperators);
	spec.operatorCount = 0;
	spec.triviaMode = triviaMode;
	if (!fp.dynarray.pushBack(grammar.prattSpecs, spec)) return invalidPratt;
	return cast(PrattId)(fp.dynarray.size(grammar.prattSpecs) - 1);
}

/// Returns the `PrattId` owned by `ownerRule`, or `invalidPratt` if none exists.
///
/// Params:
///   grammar = Grammar to search.
///   ownerRule = Rule id owning the Pratt table.
///
/// Returns: Matching `PrattId`, or `invalidPratt`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable expr = addRule(grammar, "expr");
/// immutable atom = addRule(grammar, "atom");
/// immutable table = addPrattSpec(grammar, atom, invalidRule, expr);
/// assert(findPrattForRule(grammar, expr) == table);
/// ---
PrattId findPrattForRule(ref const Grammar grammar, RuleId ownerRule) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.prattSpecs))
		if (grammar.prattSpecs[i].ownerRule == ownerRule) return cast(PrattId) i;
	return invalidPratt;
}

/// Appends an inline precedence tier (tightest-first) to `prattId` and returns its tier index, or `uint.max` on refusal.
///
/// Params:
///   grammar = Target grammar.
///   prattId = Owning Pratt table id.
///   tierName = Optional tier name for cross-file `@extend` anchoring (may be empty).
///
/// Returns: New index in `grammar.prattTiers`, or `uint.max` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable atom = addRule(grammar, "atom");
/// immutable table = addPrattSpec(grammar, atom);
/// assert(addPrattTier(grammar, table, "additive") == 0);
/// ---
uint addPrattTier(ref Grammar grammar, PrattId prattId, const(char)[] tierName = null) @trusted {
	assert(prattId < fp.dynarray.size(grammar.prattSpecs), "prattId exists in grammar");

	PrattTier tier;
	tier.prattId = prattId;
	if (tierName.length > 0) {
		std.typecons.Nullable!(fp.string.String) copied;
		copied = fp.string.clone(tierName);
		if (copied.isNull) return uint.max;
		tier.name = copied.get;
	}
	if (!fp.dynarray.pushBack(grammar.prattTiers, tier)) return uint.max;
	return cast(uint)(fp.dynarray.size(grammar.prattTiers) - 1);
}

/// Appends a declarative literal operator to `targetRule`'s Pratt ladder (either in an inline tier or via an `@extend` anchor).
///
/// Params:
///   grammar = Target grammar.
///   targetRule = Owning Pratt rule id.
///   operatorText = Non-empty literal operator text.
///   kind = Fixity and associativity.
///   resultRuleId = CST result rule wrapping this operator node.
///   anchor = Inline tier or relative extension anchor kind.
///   tierIndex = Inline tier index from `addPrattTier` when `anchor == PrattAnchorKind.inlineTier`.
///   anchorName = Target tier or operator rule name when `anchor` is `sameAs`, `above`, or `below`.
///   boundary = Keyword word-boundary policy.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable expr = addRule(grammar, "expr");
/// immutable atom = addRule(grammar, "atom");
/// immutable addRuleId = addRule(grammar, "add");
/// immutable table = addPrattSpec(grammar, atom, invalidRule, expr);
/// immutable tier = addPrattTier(grammar, table, "additive");
/// assert(addPrattRuleLiteralOp(grammar, expr, "+", OperatorKind.infixLeft, addRuleId, PrattAnchorKind.inlineTier, tier));
/// ---
bool addPrattRuleLiteralOp(ref Grammar grammar, RuleId targetRule, const(char)[] operatorText, OperatorKind kind, RuleId resultRuleId, PrattAnchorKind anchor, uint tierIndex = uint.max, const(char)[] anchorName = null, WordBoundaryMode boundary = WordBoundaryMode.none) @trusted {
	assert(targetRule < fp.dynarray.size(grammar.rules), "targetRule exists in grammar");
	assert(operatorText.length > 0, "operatorText must not be empty");
	assert(resultRuleId < fp.dynarray.size(grammar.rules), "resultRuleId exists in grammar");

	immutable litIndex = internLiteral(grammar, operatorText);
	if (litIndex == uint.max) return false;
	return appendPrattRuleOp(grammar, targetRule, resultRuleId, litIndex, invalidExpr, kind, anchor, tierIndex, anchorName, boundary);
}

/// Appends a declarative expression-matched operator (such as `call_suffix` or `` `ident` ``) to `targetRule`'s Pratt ladder.
///
/// Params:
///   grammar = Target grammar.
///   targetRule = Owning Pratt rule id.
///   operatorExpr = PEG expression matching the operator.
///   kind = Fixity and associativity.
///   resultRuleId = CST result rule wrapping this operator node.
///   anchor = Inline tier or relative extension anchor kind.
///   tierIndex = Inline tier index from `addPrattTier` when `anchor == PrattAnchorKind.inlineTier`.
///   anchorName = Target tier or operator rule name when `anchor` is `sameAs`, `above`, or `below`.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable expr = addRule(grammar, "expr");
/// immutable atom = addRule(grammar, "atom");
/// immutable callRule = addRule(grammar, "call");
/// immutable table = addPrattSpec(grammar, atom, invalidRule, expr);
/// immutable tier = addPrattTier(grammar, table, "postfix");
/// assert(addPrattRuleExprOp(grammar, expr, exprLiteral(grammar, "()"), OperatorKind.postfix, callRule, PrattAnchorKind.inlineTier, tier));
/// ---
bool addPrattRuleExprOp(ref Grammar grammar, RuleId targetRule, ExprId operatorExpr, OperatorKind kind, RuleId resultRuleId, PrattAnchorKind anchor, uint tierIndex = uint.max, const(char)[] anchorName = null) @trusted {
	assert(targetRule < fp.dynarray.size(grammar.rules), "targetRule exists in grammar");
	assert(operatorExpr < fp.dynarray.size(grammar.expressions), "operatorExpr exists in grammar");
	assert(resultRuleId < fp.dynarray.size(grammar.rules), "resultRuleId exists in grammar");

	return appendPrattRuleOp(grammar, targetRule, resultRuleId, uint.max, operatorExpr, kind, anchor, tierIndex, anchorName, WordBoundaryMode.none);
}

/// Appends a literal operator to the most recently added Pratt table `prattId`.
///
/// Params:
///   grammar = Target grammar.
///   prattId = Target Pratt table id (must be the latest table so operator ranges stay contiguous).
///   operatorText = Non-empty operator literal.
///   kind = Fixity and associativity of the operator.
///   leftPower = Left binding power.
///   rightPower = Right binding power.
///   resultRuleId = CST rule id wrapping the built expression node.
///   boundary = Word-boundary policy for keyword operators.
///
/// Returns: True on success, or false on allocation refusal or operator limit.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable atom = addRule(grammar, "atom");
/// immutable addNode = addRule(grammar, "add");
/// immutable table = addPrattSpec(grammar, atom);
/// assert(addPrattOperator(grammar, table, "+", OperatorKind.infixLeft, 10, 11, addNode));
/// ---
bool addPrattOperator(ref Grammar grammar, PrattId prattId, const(char)[] operatorText, OperatorKind kind, ubyte leftPower, ubyte rightPower, RuleId resultRuleId, WordBoundaryMode boundary = WordBoundaryMode.none) @trusted {
	assert(prattId < fp.dynarray.size(grammar.prattSpecs), "prattId exists in grammar");
	assert(operatorText.length > 0, "operatorText must not be empty");
	assert(resultRuleId < fp.dynarray.size(grammar.rules), "resultRuleId exists in grammar");
	assert(prattId + 1 == fp.dynarray.size(grammar.prattSpecs), "operators append to the newest Pratt table");

	if (fp.dynarray.size(grammar.prattOperators) >= maxPrattOperators) return false;
	immutable litIndex = internLiteral(grammar, operatorText);
	if (litIndex == uint.max) return false;
	PrattOperator entry;
	entry.literalIndex = litIndex;
	entry.operatorExpr = invalidExpr;
	entry.resultRuleId = resultRuleId;
	entry.leftPower = leftPower;
	entry.rightPower = rightPower;
	entry.kind = kind;
	entry.boundary = boundary;
	if (!fp.dynarray.pushBack(grammar.prattOperators, entry)) return false;
	grammar.prattSpecs[prattId].operatorCount += 1;
	return true;
}

/// Appends an expression-matched operator (such as `` `ident` ``) to Pratt table `prattId`.
///
/// Params:
///   grammar = Target grammar.
///   prattId = Target Pratt table id (must be the latest table).
///   operatorExpr = Expression matching the operator token.
///   kind = Fixity and associativity of the operator.
///   leftPower = Left binding power.
///   rightPower = Right binding power.
///   resultRuleId = CST rule id wrapping the built expression node.
///
/// Returns: True on success, or false on allocation refusal or operator limit.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable atom = addRule(grammar, "atom");
/// immutable infixNode = addRule(grammar, "infix");
/// immutable table = addPrattSpec(grammar, atom);
/// immutable backtickOp = exprLiteral(grammar, "`op`");
/// assert(addPrattExprOperator(grammar, table, backtickOp, OperatorKind.infixLeft, 20, 21, infixNode));
/// ---
bool addPrattExprOperator(ref Grammar grammar, PrattId prattId, ExprId operatorExpr, OperatorKind kind, ubyte leftPower, ubyte rightPower, RuleId resultRuleId) @trusted {
	assert(prattId < fp.dynarray.size(grammar.prattSpecs), "prattId exists in grammar");
	assert(operatorExpr < fp.dynarray.size(grammar.expressions), "operatorExpr exists in grammar");
	assert(resultRuleId < fp.dynarray.size(grammar.rules), "resultRuleId exists in grammar");
	assert(prattId + 1 == fp.dynarray.size(grammar.prattSpecs), "operators append to the newest Pratt table");

	if (fp.dynarray.size(grammar.prattOperators) >= maxPrattOperators) return false;
	PrattOperator entry;
	entry.literalIndex = uint.max;
	entry.operatorExpr = operatorExpr;
	entry.resultRuleId = resultRuleId;
	entry.leftPower = leftPower;
	entry.rightPower = rightPower;
	entry.kind = kind;
	if (!fp.dynarray.pushBack(grammar.prattOperators, entry)) return false;
	grammar.prattSpecs[prattId].operatorCount += 1;
	return true;
}


// --- expression builders -----------------------------------------------------

/// Creates an epsilon expression matching zero bytes.
///
/// Params:
///   grammar = Target grammar.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprEmpty(grammar) != invalidExpr);
/// ---
ExprId exprEmpty(ref Grammar grammar) {
	assert(validateInvariants(grammar), "grammar invariants hold before exprEmpty");

	return appendExpr(grammar, ExprNode(0, 0, 0, ExprKind.empty));
}

/// Creates a dot expression matching any single UTF-8 codepoint.
///
/// Params:
///   grammar = Target grammar.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprAnyChar(grammar) != invalidExpr);
/// ---
ExprId exprAnyChar(ref Grammar grammar) {
	assert(validateInvariants(grammar), "grammar invariants hold before exprAnyChar");

	return appendExpr(grammar, ExprNode(0, 0, 0, ExprKind.anyChar));
}

/// Creates a literal expression matching the exact UTF-8 byte sequence `text`.
///
/// Params:
///   grammar = Target grammar.
///   text = Literal byte sequence to match.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprLiteral(grammar, "export") != invalidExpr);
/// ---
ExprId exprLiteral(ref Grammar grammar, const(char)[] text) {
	if (text.length == 0) return exprEmpty(grammar);
	immutable index = internLiteral(grammar, text);
	if (index == uint.max) return invalidExpr;
	return appendExpr(grammar, ExprNode(index, 0, 0, ExprKind.literal));
}

/// Builds a `CharClassSpan` referencing `ranges` at `start` with its 128-bit ASCII fast-path bitmap and optional Unicode property masks precomputed.
///
/// Params:
///   ranges = Inclusive sorted codepoint ranges for the class.
///   start = First range index inside `charRanges`.
///   negation = Positive or negated match polarity.
///   unicodePosMask = Bitwise OR of positive `fp.string.unicode.UnicodeProperty` flags (`\p{...}`).
///   unicodeNegMask = Bitwise OR of negated `fp.string.unicode.UnicodeProperty` flags (`\P{...}`).
///
/// Returns: Populated `CharClassSpan`.
///
/// Examples:
/// ---
/// static immutable uint[2][1] digits = [['0', '9']];
/// immutable span = makeCharClassSpan(digits[], 0, NegationMode.positive);
/// assert((span.asciiBits['5' >> 6] & (1UL << ('5' & 63))) != 0);
/// assert((span.asciiBits['a' >> 6] & (1UL << ('a' & 63))) == 0);
/// ---
CharClassSpan makeCharClassSpan(const(uint[2])[] ranges, uint start, NegationMode negation = NegationMode.positive, ushort unicodePosMask = 0, ushort unicodeNegMask = 0) @safe {
	ulong[2] asciiBits = [0, 0];
	if ((unicodePosMask | unicodeNegMask) != 0)
		asciiBits = fp.string.unicode.asciiBitsForProperties(unicodePosMask, unicodeNegMask);
	foreach (range; ranges) {
		if (range[0] < 128) {
			immutable limit = range[1] < 127 ? range[1] : 127;
			foreach (code; range[0] .. limit + 1)
				asciiBits[code >> 6] |= 1UL << (code & 63);
		}
	}
	if (negation == NegationMode.negated) {
		asciiBits[0] = ~asciiBits[0];
		asciiBits[1] = ~asciiBits[1];
	}
	return CharClassSpan(asciiBits, start, cast(uint) ranges.length, unicodePosMask, unicodeNegMask, negation);
}

/// Creates a character class expression from `ranges` (each `[low, high]`) and optional O(1) Unicode property masks, sorting and merging overlaps automatically.
///
/// Params:
///   grammar = Target grammar.
///   ranges = Inclusive Unicode codepoint ranges.
///   negation = Positive or negated polarity.
///   unicodePosMask = Bitwise OR of positive `fp.string.unicode.UnicodeProperty` flags (`\p{...}`).
///   unicodeNegMask = Bitwise OR of negated `fp.string.unicode.UnicodeProperty` flags (`\P{...}`).
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// static immutable uint[2][2] ranges = [['a', 'z'], ['0', '9']];
/// assert(exprCharClass(grammar, ranges[], NegationMode.positive) != invalidExpr);
/// ---
ExprId exprCharClass(ref Grammar grammar, const(uint[2])[] ranges, NegationMode negation = NegationMode.positive, ushort unicodePosMask = 0, ushort unicodeNegMask = 0) @trusted {
	assert(ranges.length <= maxCharClassRanges, "character class range count stays within bound");

	fp.dynarray.DynamicArray!(uint[2]) sorted;
	scope(exit) fp.dynarray.free(sorted);
	foreach (range; ranges) {
		assert(range[0] <= range[1], "character class range low does not exceed high");
		if (!fp.dynarray.pushBack(sorted, range)) return invalidExpr;
	}
	if (fp.dynarray.size(sorted) > 1)
		std.algorithm.sorting.sort!compareCodepointRange(fp.dynarray.slice(sorted));

	immutable startIndex = cast(uint) fp.dynarray.size(grammar.charRanges);
	uint mergedCount = 0;
	foreach (i; 0 .. fp.dynarray.size(sorted)) {
		immutable next = sorted[i];
		if (mergedCount > 0 && next[0] <= grammar.charRanges[startIndex + mergedCount - 1][1] + 1) {
			if (next[1] > grammar.charRanges[startIndex + mergedCount - 1][1])
				grammar.charRanges[startIndex + mergedCount - 1][1] = next[1];
			continue;
		}
		if (!fp.dynarray.pushBack(grammar.charRanges, next)) {
			cast(void) fp.dynarray.resize(grammar.charRanges, startIndex);
			return invalidExpr;
		}
		++mergedCount;
	}

	immutable classIndex = cast(uint) fp.dynarray.size(grammar.charClasses);
	const mergedRanges = fp.dynarray.slice(grammar.charRanges)[startIndex .. startIndex + mergedCount];
	if (!fp.dynarray.pushBack(grammar.charClasses, makeCharClassSpan(mergedRanges, startIndex, negation, unicodePosMask, unicodeNegMask))) {
		cast(void) fp.dynarray.resize(grammar.charRanges, startIndex);
		return invalidExpr;
	}
	return appendExpr(grammar, ExprNode(classIndex, 0, 0, ExprKind.charClass));
}

/// Creates a sequence expression concatenating `items` in order.
///
/// Params:
///   grammar = Target grammar.
///   items = Ordered child expression ids.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable first = exprLiteral(grammar, "a");
/// immutable second = exprLiteral(grammar, "b");
/// immutable ExprId[2] items = [first, second];
/// assert(exprSequence(grammar, items[]) != invalidExpr);
/// ---
ExprId exprSequence(ref Grammar grammar, const(ExprId)[] items) {
	if (items.length == 0) return exprEmpty(grammar);
	if (items.length == 1) return items[0];
	return appendComposite(grammar, ExprKind.sequence, items);
}

/// Creates an ordered PEG choice expression across `alternatives`.
///
/// Params:
///   grammar = Target grammar.
///   alternatives = Ordered alternative expression ids.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable first = exprLiteral(grammar, "a");
/// immutable second = exprLiteral(grammar, "b");
/// immutable ExprId[2] items = [first, second];
/// assert(exprChoice(grammar, items[]) != invalidExpr);
/// ---
ExprId exprChoice(ref Grammar grammar, const(ExprId)[] alternatives) {
	assert(alternatives.length > 0, "choice needs at least one alternative");

	if (alternatives.length == 1) return alternatives[0];
	return appendComposite(grammar, ExprKind.choice, alternatives);
}

/// Creates a greedy zero-or-more repetition `child*`.
///
/// Params:
///   grammar = Target grammar.
///   child = Repeated child expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprZeroOrMore(grammar, exprLiteral(grammar, "x")) != invalidExpr);
/// ---
ExprId exprZeroOrMore(ref Grammar grammar, ExprId child) {
	assert(child < fp.dynarray.size(grammar.expressions), "child expression exists");

	return appendExpr(grammar, ExprNode(child, 0, 0, ExprKind.zeroOrMore));
}

/// Creates a greedy one-or-more repetition `child+`.
///
/// Params:
///   grammar = Target grammar.
///   child = Repeated child expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprOneOrMore(grammar, exprLiteral(grammar, "x")) != invalidExpr);
/// ---
ExprId exprOneOrMore(ref Grammar grammar, ExprId child) {
	assert(child < fp.dynarray.size(grammar.expressions), "child expression exists");

	return appendExpr(grammar, ExprNode(child, 0, 0, ExprKind.oneOrMore));
}

/// Creates an optional expression `child?`.
///
/// Params:
///   grammar = Target grammar.
///   child = Optional child expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprOptional(grammar, exprLiteral(grammar, "x")) != invalidExpr);
/// ---
ExprId exprOptional(ref Grammar grammar, ExprId child) {
	assert(child < fp.dynarray.size(grammar.expressions), "child expression exists");

	return appendExpr(grammar, ExprNode(child, 0, 0, ExprKind.optional));
}

/// Creates a zero-width positive lookahead `&child`.
///
/// Params:
///   grammar = Target grammar.
///   child = Lookahead expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprAnd(grammar, exprLiteral(grammar, "}")) != invalidExpr);
/// ---
ExprId exprAnd(ref Grammar grammar, ExprId child) {
	assert(child < fp.dynarray.size(grammar.expressions), "child expression exists");

	return appendExpr(grammar, ExprNode(child, 0, 0, ExprKind.andPredicate));
}

/// Creates a zero-width negative lookahead `!child`.
///
/// Params:
///   grammar = Target grammar.
///   child = Negated lookahead expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprNot(grammar, exprAnyChar(grammar)) != invalidExpr);
/// ---
ExprId exprNot(ref Grammar grammar, ExprId child) {
	assert(child < fp.dynarray.size(grammar.expressions), "child expression exists");

	return appendExpr(grammar, ExprNode(child, 0, 0, ExprKind.notPredicate));
}

/// Creates a rule invocation referencing `ruleId`.
///
/// Params:
///   grammar = Target grammar.
///   ruleId = Target rule id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "item");
/// assert(exprRuleRef(grammar, rule) != invalidExpr);
/// ---
ExprId exprRuleRef(ref Grammar grammar, RuleId ruleId) {
	assert(ruleId < fp.dynarray.size(grammar.rules), "ruleId exists in grammar");

	return appendExpr(grammar, ExprNode(ruleId, 0, 0, ExprKind.ruleRef));
}

/// Creates a cut/commit point preventing silent backtracking out of the active choice branch.
///
/// Params:
///   grammar = Target grammar.
///   label = Optional failure label raised if a later element in this committed sequence fails.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprCut(grammar) != invalidExpr);
/// ---
ExprId exprCut(ref Grammar grammar, LabelId label = invalidLabel) {
	assert(label == invalidLabel || label < fp.dynarray.size(grammar.labels), "cut label exists or is invalid");

	return appendExpr(grammar, ExprNode(label, 0, 0, ExprKind.cut));
}

/// Creates an explicit labeled failure expression raising `label`.
///
/// Params:
///   grammar = Target grammar.
///   label = Registered failure label id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable label = internLabel(grammar, "bad_token");
/// assert(exprLabeledFail(grammar, label) != invalidExpr);
/// ---
ExprId exprLabeledFail(ref Grammar grammar, LabelId label) {
	assert(label < fp.dynarray.size(grammar.labels), "failure label exists");

	return appendExpr(grammar, ExprNode(label, 0, 0, ExprKind.labeledFail));
}

/// Wraps `bodyExpr` with a recovery expression `recoveryExpr` catching `label` (or any committed failure when `label == invalidLabel`).
///
/// Params:
///   grammar = Target grammar.
///   bodyExpr = Primary expression to attempt.
///   label = Failure label to catch, or `invalidLabel` for any committed failure.
///   recoveryExpr = Recovery expression executed when the failure is caught.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable label = internLabel(grammar, "semi");
/// assert(exprRecover(grammar, exprLiteral(grammar, ";"), label, exprEmpty(grammar)) != invalidExpr);
/// ---
ExprId exprRecover(ref Grammar grammar, ExprId bodyExpr, LabelId label, ExprId recoveryExpr) {
	assert(bodyExpr < fp.dynarray.size(grammar.expressions), "bodyExpr exists");
	assert(label == invalidLabel || label < fp.dynarray.size(grammar.labels), "label exists or is invalid");
	assert(recoveryExpr < fp.dynarray.size(grammar.expressions), "recoveryExpr exists");

	return appendExpr(grammar, ExprNode(bodyExpr, label, recoveryExpr, ExprKind.recover));
}

/// Creates a Pratt precedence-climbing expression backed by `prattId`.
///
/// Params:
///   grammar = Target grammar.
///   prattId = Registered Pratt table id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable atom = addRule(grammar, "atom");
/// immutable table = addPrattSpec(grammar, atom);
/// assert(exprPratt(grammar, table) != invalidExpr);
/// ---
ExprId exprPratt(ref Grammar grammar, PrattId prattId) {
	assert(prattId < fp.dynarray.size(grammar.prattSpecs), "prattId exists");

	return appendExpr(grammar, ExprNode(prattId, 0, 0, ExprKind.pratt));
}

/// Creates a lexical hook expression invoking `hookId`.
///
/// Params:
///   grammar = Target grammar.
///   hookId = Registered lexical hook id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable hook = registerLexicalHook(grammar, "raw", &matchMultiQuoteRawString);
/// assert(exprLexicalHook(grammar, hook) != invalidExpr);
/// ---
ExprId exprLexicalHook(ref Grammar grammar, HookId hookId) {
	assert(hookId < fp.dynarray.size(grammar.hooks), "hookId exists");

	return appendExpr(grammar, ExprNode(hookId, 0, 0, ExprKind.lexicalHook));
}

/// Wraps `inner` as an explicit leaf token of kind `tokenKind`.
///
/// Params:
///   grammar = Target grammar.
///   inner = Inner expression id.
///   tokenKind = Token kind stored on the emitted CST leaf (`keywordToken` and `invalidToken` are reserved).
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprToken(grammar, exprLiteral(grammar, "fn"), 4) != invalidExpr);
/// ---
ExprId exprToken(ref Grammar grammar, ExprId inner, TokenKind tokenKind) {
	assert(inner < fp.dynarray.size(grammar.expressions), "inner expression exists");

	return appendExpr(grammar, ExprNode(inner, tokenKind, 0, ExprKind.token));
}

/// Creates an always-failing expression (`<never>`).
///
/// Params:
///   grammar = Target grammar.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprNever(grammar) != invalidExpr);
/// ---
ExprId exprNever(ref Grammar grammar) {
	assert(validateInvariants(grammar), "grammar invariants hold before exprNever");
	return appendExpr(grammar, ExprNode(0, 0, 0, ExprKind.never));
}

/// Creates a capture expression matching `inner` and storing its byte span into `slot`.
///
/// Params:
///   grammar = Target grammar.
///   inner = Sub-expression whose matched span is captured.
///   slot = Target `CaptureSlotId`.
///   scopeKind = Local rule-scoped capture or dynamic cross-rule push.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable slot = internCaptureSlot(grammar, "q");
/// assert(exprCapture(grammar, exprLiteral(grammar, "\"\"\""), slot) != invalidExpr);
/// ---
ExprId exprCapture(ref Grammar grammar, ExprId inner, CaptureSlotId slot, CaptureScopeKind scopeKind = CaptureScopeKind.local) @trusted {
	assert(inner < fp.dynarray.size(grammar.expressions), "capture inner expression exists");
	assert(slot < fp.dynarray.size(grammar.captureSlots), "capture slot exists");

	return appendExpr(grammar, ExprNode(inner, slot, scopeKind, ExprKind.capture));
}

/// Creates a backreference matching the active captured slice in `slot`.
///
/// Params:
///   grammar = Target grammar.
///   slot = Interned `CaptureSlotId`.
///   mode = Exact byte match or ASCII case-insensitive comparison.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable slot = internCaptureSlot(grammar, "tag");
/// assert(exprBackref(grammar, slot) != invalidExpr);
/// ---
ExprId exprBackref(ref Grammar grammar, CaptureSlotId slot, BackrefMode mode = BackrefMode.exact) @trusted {
	assert(slot < fp.dynarray.size(grammar.captureSlots), "backref slot exists");

	return appendExpr(grammar, ExprNode(slot, mode, 0, ExprKind.backref));
}

/// Wraps `inner` in a backtrackable context scope (`<scope(inner)>`) restoring all captures, indents, and flags pushed inside on exit.
///
/// Params:
///   grammar = Target grammar.
///   inner = Scoped inner expression id.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprContextScope(grammar, exprLiteral(grammar, "a")) != invalidExpr);
/// ---
ExprId exprContextScope(ref Grammar grammar, ExprId inner) @trusted {
	assert(inner < fp.dynarray.size(grammar.expressions), "scoped inner expression exists");

	return appendExpr(grammar, ExprNode(inner, 0, 0, ExprKind.contextScope));
}

/// Creates a column, indentation, or scoped mode-flag operation (`<sol>`, `<same>`, `<more>`, `<align>`, `<indent>`, `<if(flag)>`).
///
/// Params:
///   grammar = Target grammar.
///   opKind = Layout or mode-flag operation kind.
///   flagId = Target `FlagId` for flag operations, or `invalidFlag`.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprLayoutOp(grammar, LayoutOpKind.sol) != invalidExpr);
/// ---
ExprId exprLayoutOp(ref Grammar grammar, LayoutOpKind opKind, FlagId flagId = invalidFlag) @trusted {
	assert((opKind < LayoutOpKind.setFlag) || flagId < fp.dynarray.size(grammar.flags), "flagId exists for flag operation");

	return appendExpr(grammar, ExprNode(opKind, flagId, 0, ExprKind.layoutOp));
}

/// Wraps `inner` with a named CST child field label (`field:inner`).
///
/// Params:
///   grammar = Target grammar.
///   inner = Child expression id.
///   fieldId = Interned `FieldId`.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable field = internField(grammar, "name");
/// assert(exprField(grammar, exprLiteral(grammar, "x"), field) != invalidExpr);
/// ---
ExprId exprField(ref Grammar grammar, ExprId inner, FieldId fieldId) @trusted {
	assert(inner < fp.dynarray.size(grammar.expressions), "field inner expression exists");
	assert(fieldId < fp.dynarray.size(grammar.fields), "fieldId exists");

	return appendExpr(grammar, ExprNode(inner, fieldId, 0, ExprKind.field));
}

/// Creates an explicit committed failure reporting `message` (`^"message"` / `^label("message")`).
///
/// Params:
///   grammar = Target grammar.
///   message = Non-empty diagnostic message.
///   label = Optional failure label id, or `invalidLabel`.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprFailMessage(grammar, "octal requires 0o") != invalidExpr);
/// ---
ExprId exprFailMessage(ref Grammar grammar, const(char)[] message, LabelId label = invalidLabel) @trusted {
	assert(label == invalidLabel || label < fp.dynarray.size(grammar.labels), "fail label exists or is invalid");

	immutable msgIdx = internCustomError(grammar, message);
	if (msgIdx == uint.max) return invalidExpr;
	return appendExpr(grammar, ExprNode(msgIdx, label, 0, ExprKind.failMessage));
}

/// Creates a deferred `@hook(name)` expression resolved to a registered `HookId` during `compileGrammar`.
///
/// Params:
///   grammar = Target grammar.
///   hookName = Non-empty registered hook name.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprNamedHook(grammar, "raw_string") != invalidExpr);
/// ---
ExprId exprNamedHook(ref Grammar grammar, const(char)[] hookName) @trusted {
	assert(hookName.length > 0, "hook name must not be empty");

	uint hookNameIndex = uint.max;
	foreach (i; 0 .. fp.dynarray.size(grammar.hookNames)) {
		if (fp.string.equal(grammar.hookNames[i], hookName)) {
			hookNameIndex = cast(uint) i;
			break;
		}
	}
	if (hookNameIndex == uint.max) {
		fp.string.String copied;
		if (!cloneStringField(copied, hookName)) return invalidExpr;
		if (!fp.dynarray.pushBack(grammar.hookNames, copied)) return invalidExpr;
		hookNameIndex = cast(uint)(fp.dynarray.size(grammar.hookNames) - 1);
	}
	return appendExpr(grammar, ExprNode(hookNameIndex, 0, 0, ExprKind.namedHook));
}

/// Creates a deferred `<reserved>` expression matching any registered keyword in `Grammar.reservedKeywords` at a word boundary.
///
/// Params:
///   grammar = Target grammar.
///
/// Returns: New `ExprId`, or `invalidExpr` on refusal.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// assert(exprReservedWord(grammar) != invalidExpr);
/// ---
ExprId exprReservedWord(ref Grammar grammar) {
	assert(validateInvariants(grammar), "grammar invariants hold before exprReservedWord");
	return appendExpr(grammar, ExprNode(0, 0, 0, ExprKind.reservedWord));
}

/// Appends a declarative `bad` -> `good` fix-it example to `set`, returning its index or `fp.pointer.notFound` on refusal.
///
/// Params:
///   set = Target fix-it set (such as `grammar.fixits`).
///   code = Diagnostic code (such as `"D001"`).
///   message = Diagnostic message shown when matched.
///   fixTitle = Quick-fix menu title.
///   badTemplate = Erroneous pattern, optionally using `$var:RuleName` metavariables.
///   goodTemplate = Replacement template, optionally referencing `$var`.
///   tier = Compilation tier (`FixitTier.automatic` by default).
///
/// Returns: Index of the new example, or `fp.pointer.notFound` on allocation refusal.
///
/// Examples:
/// ---
/// FixitSet set;
/// scope(exit) free(set);
/// immutable index = addFixitExample(set, "D001", "missing type", "Add `: _`", "$name:Ident = $value:Num", "$name : _ = $value");
/// assert(index == 0);
/// ---
size_t addFixitExample(ref FixitSet set, const(char)[] code, const(char)[] message, const(char)[] fixTitle, const(char)[] badTemplate, const(char)[] goodTemplate, FixitTier tier = FixitTier.automatic) @trusted {
	assert(badTemplate.length > 0, "badTemplate must not be empty");
	assert(message.length > 0, "diagnostic message must not be empty");

	FixitExample entry;
	entry.tier = tier;
	if (!cloneStringField(entry.code, code) || !cloneStringField(entry.message, message) || !cloneStringField(entry.fixTitle, fixTitle) || !cloneStringField(entry.badTemplate, badTemplate) || !cloneStringField(entry.goodTemplate, goodTemplate)) {
		fp.lifecycle.endLifetime(entry);
		return fp.pointer.notFound;
	}
	if (!fp.dynarray.pushBack(set.examples, entry)) return fp.pointer.notFound;
	return fp.dynarray.size(set.examples) - 1;
}

/// Attaches a concrete sample value for metavariable `name` on example `exampleIndex` for build-time self-verification.
///
/// Params:
///   set = Target fix-it set (such as `grammar.fixits`).
///   exampleIndex = Index returned by `addFixitExample`.
///   name = Metavariable name without leading `$`.
///   sampleText = Concrete source slice substituted during verification.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// FixitSet set;
/// scope(exit) free(set);
/// immutable index = addFixitExample(set, "D001", "missing type", "Add `: _`", "$name:Ident = $value:Num", "$name : _ = $value");
/// assert(addFixitSample(set, index, "name", "x"));
/// assert(addFixitSample(set, index, "value", "1"));
/// ---
bool addFixitSample(ref FixitSet set, size_t exampleIndex, const(char)[] name, const(char)[] sampleText) @trusted {
	assert(exampleIndex < fp.dynarray.size(set.examples), "exampleIndex exists in FixitSet");
	assert(name.length > 0, "metavariable name must not be empty");

	MetaSample binding;
	if (!cloneStringField(binding.name, name) || !cloneStringField(binding.sampleText, sampleText)) {
		fp.lifecycle.endLifetime(binding);
		return false;
	}
	return fp.dynarray.pushBack(set.examples[exampleIndex].samples, binding);
}


// --- compilation and static checks -------------------------------------------

/// Runs static grammar checks (`FIRST`/`FOLLOW` sets, left-recursion check, prefix-shadowing, unreachable-alternative, and uncommitted-keyword warnings) and compiles `grammar` into a self-contained `CompiledGrammar`.
/// On fatal grammar errors or allocation refusal, `result.ok` is false and any diagnostics are recorded in `result.warnings`.
///
/// Params:
///   grammar = Grammar to analyze and compile.
///
/// Returns: Self-contained `CompiledGrammar`; release with `free`.
///
/// Examples:
/// ---
/// Grammar grammar;
/// scope(exit) free(grammar);
/// immutable rule = addRule(grammar, "greeting");
/// setRuleBody(grammar, rule, exprLiteral(grammar, "hello"));
/// setStartRule(grammar, rule);
/// auto compiled = compileGrammar(grammar);
/// scope(exit) free(compiled);
/// assert(compiled.ok);
/// assert(validateInvariants(compiled));
/// ---
CompiledGrammar compileGrammar(ref const Grammar grammar) @trusted {
	assert(validateInvariants(grammar), "grammar invariants hold before compileGrammar");

	CompiledGrammar compiled;
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	if (ruleCount == 0 || grammar.startRule == invalidRule) {
		cast(void) pushWarning(compiled, WarningKind.undefinedRule, invalidRule, invalidExpr, "grammar has no start rule");
		return compiled;
	}
	if (!copyBaseTables(grammar, compiled)) {
		free(compiled);
		return CompiledGrammar.init;
	}
	if (!verifyRuleBodies(grammar, compiled)) return compiled;
	if (!compilePrattTables(grammar, compiled)) return compiled;
	fp.dynarray.DynamicArray!ByteSet slotFirsts;
	scope(exit) fp.dynarray.free(slotFirsts);
	if (!computeFirstSets(grammar, compiled, slotFirsts)) {
		free(compiled);
		return CompiledGrammar.init;
	}
	if (!checkLeftRecursion(grammar, compiled, fp.dynarray.slice(slotFirsts))) return compiled;
	computeFollowSets(grammar, compiled, fp.dynarray.slice(slotFirsts));
	lintChoices(grammar, compiled, fp.dynarray.slice(slotFirsts));
	if (!emitAllBytecode(grammar, compiled, fp.dynarray.slice(slotFirsts))) {
		free(compiled);
		return CompiledGrammar.init;
	}
	compiled.ok = true;

	assert(validateInvariants(compiled), "compiled grammar invariants hold after compileGrammar");
	return compiled;
}

/// Checks structural invariants of `grammar`: valid indices for all rules, expressions, children, literals, character classes, and Pratt specs.
///
/// Params:
///   grammar = Grammar to validate.
///
/// Returns: True if every index and range is in bounds.
///
/// Examples:
/// ---
/// Grammar grammar;
/// assert(validateInvariants(grammar));
/// ---
bool validateInvariants(ref const Grammar grammar) @trusted {
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	immutable exprCount = fp.dynarray.size(grammar.expressions);
	if (grammar.startRule != invalidRule && grammar.startRule >= ruleCount) return false;
	if (grammar.triviaRule != invalidRule && grammar.triviaRule >= ruleCount) return false;
	if (grammar.wordContinueRule != invalidRule && grammar.wordContinueRule >= ruleCount) return false;
	if (grammar.defaultSkipRule != invalidRule && grammar.defaultSkipRule >= ruleCount) return false;
	foreach (i; 0 .. ruleCount) {
		const rule = &grammar.rules[i];
		if (rule.bodyExpr != invalidExpr && rule.bodyExpr >= exprCount) return false;
		if (rule.recoveryExpr != invalidExpr && rule.recoveryExpr >= exprCount) return false;
		if (rule.flagScopeMode != FlagScopeMode.none && rule.withFlag >= fp.dynarray.size(grammar.flags)) return false;
	}
	foreach (i; 0 .. exprCount) {
		if (!validateExprNode(grammar, grammar.expressions[i])) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.charClasses)) {
		const span = grammar.charClasses[i];
		if (span.start + span.count > fp.dynarray.size(grammar.charRanges)) return false;
	}
	return validatePrattInvariants(grammar);
}

/// Checks structural invariants of `compiled`: valid bytecode targets, rule entry points, literal/class/Pratt/hook indices.
///
/// Params:
///   compiled = Compiled grammar to validate.
///
/// Returns: True if all invariants hold.
///
/// Examples:
/// ---
/// CompiledGrammar empty;
/// assert(validateInvariants(empty));
/// ---
bool validateInvariants(ref const CompiledGrammar compiled) @trusted {
	if (!compiled.ok) return true;
	immutable ruleCount = fp.dynarray.size(compiled.rules);
	immutable codeCount = fp.dynarray.size(compiled.code);
	if (ruleCount == 0 || codeCount == 0) return false;
	if (compiled.startRule >= ruleCount) return false;
	if (compiled.triviaRule != invalidRule && compiled.triviaRule >= ruleCount) return false;
	foreach (i; 0 .. ruleCount) {
		if (compiled.rules[i].entryPc >= codeCount) return false;
		if (compiled.rules[i].recoveryPc != noTarget && compiled.rules[i].recoveryPc >= codeCount) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.charClasses)) {
		const span = compiled.charClasses[i];
		if (span.start + span.count > fp.dynarray.size(compiled.charRanges)) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.predictTables)) {
		foreach (slot; compiled.predictTables[i].targets)
			if (slot != noTarget && slot >= codeCount) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.keywordSets)) {
		const kw = compiled.keywordSets[i];
		if (kw.literalStart + kw.literalCount > fp.dynarray.size(compiled.keywordLiterals)) return false;
		if (kw.boundaryClass != noTarget && kw.boundaryClass >= fp.dynarray.size(compiled.charClasses)) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.tokenPairs)) {
		const pair = compiled.tokenPairs[i];
		if (pair.ruleId >= ruleCount) return false;
		if (pair.keywordSetIndex != noTarget && pair.keywordSetIndex >= fp.dynarray.size(compiled.keywordSets)) return false;
	}
	if (fp.dynarray.size(compiled.fastTriviaTables) != fp.dynarray.size(compiled.fastTrivia)) return false;
	if (fp.dynarray.size(compiled.tokenPairContTables) != fp.dynarray.size(compiled.tokenPairs)) return false;
	return true;
}


// --- helpers -----------------------------------------------------------------

private bool cloneStringField(ref fp.string.String target, const(char)[] text) {
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(text);
	if (copied.isNull) return false;
	target = copied.get;
	return true;
}

private bool compareCodepointRange(in uint[2] left, in uint[2] right) {
	if (left[0] != right[0]) return left[0] < right[0];
	return left[1] < right[1];
}

private ExprId appendExpr(ref Grammar grammar, ExprNode node) @trusted {
	if (fp.dynarray.size(grammar.expressions) >= maxExprCount) return invalidExpr;
	if (!fp.dynarray.pushBack(grammar.expressions, node)) return invalidExpr;
	return cast(ExprId)(fp.dynarray.size(grammar.expressions) - 1);
}

private ExprId appendComposite(ref Grammar grammar, ExprKind kind, const(ExprId)[] items) @trusted {
	immutable start = cast(uint) fp.dynarray.size(grammar.children);
	foreach (child; items) {
		assert(child < fp.dynarray.size(grammar.expressions), "composite child expression exists");
		if (!fp.dynarray.pushBack(grammar.children, child)) {
			cast(void) fp.dynarray.resize(grammar.children, start);
			return invalidExpr;
		}
	}
	immutable created = appendExpr(grammar, ExprNode(start, cast(uint) items.length, 0, kind));
	if (created == invalidExpr) cast(void) fp.dynarray.resize(grammar.children, start);
	return created;
}

private uint internLiteral(ref Grammar grammar, const(char)[] text) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.literals))
		if (fp.string.equal(grammar.literals[i], text)) return cast(uint) i;
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(text);
	if (copied.isNull) return uint.max;
	fp.string.String literal = copied.get;
	if (!fp.dynarray.pushBack(grammar.literals, literal)) return uint.max;
	return cast(uint)(fp.dynarray.size(grammar.literals) - 1);
}

private bool validatePrattInvariants(ref const Grammar grammar) @trusted {
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	immutable exprCount = fp.dynarray.size(grammar.expressions);
	foreach (i; 0 .. fp.dynarray.size(grammar.prattSpecs)) {
		const spec = grammar.prattSpecs[i];
		if (spec.ownerRule != invalidRule && spec.ownerRule >= ruleCount) return false;
		if (spec.atomRule >= ruleCount) return false;
		if (spec.triviaRule != invalidRule && spec.triviaRule >= ruleCount) return false;
		if (spec.operatorStart + spec.operatorCount > fp.dynarray.size(grammar.prattOperators)) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.prattTiers))
		if (grammar.prattTiers[i].prattId >= fp.dynarray.size(grammar.prattSpecs)) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (entry.targetRule >= ruleCount || entry.resultRuleId >= ruleCount) return false;
		if (entry.literalIndex != uint.max && entry.literalIndex >= fp.dynarray.size(grammar.literals)) return false;
		if (entry.operatorExpr != invalidExpr && entry.operatorExpr >= exprCount) return false;
		if (entry.anchor == PrattAnchorKind.inlineTier && entry.tierIndex >= fp.dynarray.size(grammar.prattTiers)) return false;
	}
	return true;
}

private bool validateExtendedExprNode(ref const Grammar grammar, const ExprNode node, size_t exprCount) @trusted {
	switch (node.kind) {
		case ExprKind.capture:
			return node.first < exprCount && node.second < fp.dynarray.size(grammar.captureSlots);
		case ExprKind.backref:
			return node.first < fp.dynarray.size(grammar.captureSlots);
		case ExprKind.layoutOp:
			return node.first <= LayoutOpKind.max && (node.first < LayoutOpKind.setFlag || node.second < fp.dynarray.size(grammar.flags));
		case ExprKind.field:
			return node.first < exprCount && node.second < fp.dynarray.size(grammar.fields);
		case ExprKind.failMessage:
			return node.first < fp.dynarray.size(grammar.customErrors) && (node.second == invalidLabel || node.second < fp.dynarray.size(grammar.labels));
		case ExprKind.namedHook:
			return node.first < fp.dynarray.size(grammar.hookNames);
		case ExprKind.contextScope:
			return node.first < exprCount;
		default:
			return true;
	}
}

private bool validateExprNode(ref const Grammar grammar, const ExprNode node) @trusted {
	immutable exprCount = fp.dynarray.size(grammar.expressions);
	switch (node.kind) {
		case ExprKind.literal:
			return node.first < fp.dynarray.size(grammar.literals);
		case ExprKind.charClass:
			return node.first < fp.dynarray.size(grammar.charClasses);
		case ExprKind.sequence:
		case ExprKind.choice:
			return node.first + node.second <= fp.dynarray.size(grammar.children);
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.optional:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
			return node.first < exprCount;
		case ExprKind.ruleRef:
			return node.first < fp.dynarray.size(grammar.rules);
		case ExprKind.cut:
			return node.first == invalidLabel || node.first < fp.dynarray.size(grammar.labels);
		case ExprKind.labeledFail:
			return node.first < fp.dynarray.size(grammar.labels);
		case ExprKind.recover:
			return node.first < exprCount && node.third < exprCount;
		case ExprKind.pratt:
			return node.first < fp.dynarray.size(grammar.prattSpecs);
		case ExprKind.lexicalHook:
			return node.first < fp.dynarray.size(grammar.hooks);
		default:
			return validateExtendedExprNode(grammar, node, exprCount);
	}
}

private bool pushWarning(ref CompiledGrammar compiled, WarningKind kind, RuleId ruleId, ExprId exprId, const(char)[] text) @trusted {
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(text);
	if (copied.isNull) return false;
	GrammarWarning warning;
	warning.detail = copied.get;
	warning.ruleId = ruleId;
	warning.exprId = exprId;
	warning.kind = kind;
	return fp.dynarray.pushBack(compiled.warnings, warning);
}

private bool cloneStringList(ref const fp.dynarray.DynamicArray!(fp.string.String) source, ref fp.dynarray.DynamicArray!(fp.string.String) target) @trusted {
	foreach (i; 0 .. fp.dynarray.size(source)) {
		std.typecons.Nullable!(fp.string.String) copied;
		copied = fp.string.clone(source[i]);
		if (copied.isNull) return false;
		fp.string.String item = copied.get;
		if (!fp.dynarray.pushBack(target, item)) return false;
	}
	return true;
}

private bool cloneCompiledRule(ref const RuleDef source, ref CompiledRule target) @trusted {
	std.typecons.Nullable!(fp.string.String) copiedName;
	copiedName = fp.string.clone(source.name);
	if (copiedName.isNull) return false;
	target.name = copiedName.get;
	if (fp.string.size(source.actionName) > 0) {
		std.typecons.Nullable!(fp.string.String) copiedAction;
		copiedAction = fp.string.clone(source.actionName);
		if (copiedAction.isNull) {
			fp.lifecycle.endLifetime(target);
			return false;
		}
		target.actionName = copiedAction.get;
	}
	if (fp.string.size(source.actionSource) > 0) {
		std.typecons.Nullable!(fp.string.String) copiedSource;
		copiedSource = fp.string.clone(source.actionSource);
		if (copiedSource.isNull) {
			fp.lifecycle.endLifetime(target);
			return false;
		}
		target.actionSource = copiedSource.get;
	}
	if (fp.string.size(source.expectLabel) > 0) {
		if (!cloneStringField(target.expectLabel, fp.string.slice(source.expectLabel))) {
			fp.lifecycle.endLifetime(target);
			return false;
		}
	}
	target.recoveryLabel = source.recoveryLabel;
	target.role = source.role;
	target.semanticKind = source.semanticKind;
	target.delimiterKind = source.delimiterKind;
	target.topLevel = source.topLevel;
	target.actionKind = source.actionKind;
	target.layoutScope = source.layoutScope;
	return true;
}

private HookId findHookByName(ref const Grammar grammar, const(char)[] name) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.hooks))
		if (fp.string.equal(grammar.hooks[i].name, name)) return cast(HookId) i;
	return noHook;
}

private bool copyBaseTables(ref const Grammar grammar, ref CompiledGrammar compiled) @trusted {
	compiled.startRule = grammar.startRule;
	compiled.triviaRule = grammar.triviaRule;
	compiled.indentPolicy = grammar.indentPolicy;
	if (!cloneStringList(grammar.literals, compiled.literals)) return false;
	if (!cloneStringList(grammar.labels, compiled.labels)) return false;
	if (!cloneStringList(grammar.captureSlots, compiled.captureSlots)) return false;
	if (!cloneStringList(grammar.fields, compiled.fields)) return false;
	if (!cloneStringList(grammar.flags, compiled.flags)) return false;
	if (!cloneStringList(grammar.customErrors, compiled.customErrors)) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.charRanges))
		if (!fp.dynarray.pushBack(compiled.charRanges, grammar.charRanges[i])) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.charClasses))
		if (!fp.dynarray.pushBack(compiled.charClasses, grammar.charClasses[i])) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattSpecs))
		if (!fp.dynarray.pushBack(compiled.prattSpecs, grammar.prattSpecs[i])) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.hooks)) {
		std.typecons.Nullable!(fp.string.String) copied;
		copied = fp.string.clone(grammar.hooks[i].name);
		if (copied.isNull) return false;
		LexicalHookEntry entry;
		entry.callback = grammar.hooks[i].callback;
		entry.contextCallback = grammar.hooks[i].contextCallback;
		entry.userData = cast(void*) grammar.hooks[i].userData;
		entry.name = copied.get;
		entry.tokenKind = grammar.hooks[i].tokenKind;
		if (!fp.dynarray.pushBack(compiled.hooks, entry)) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		CompiledRule rule;
		if (!cloneCompiledRule(grammar.rules[i], rule)) return false;
		if (!fp.dynarray.pushBack(compiled.rules, rule)) return false;
	}
	return true;
}

private bool verifyRuleBodies(ref const Grammar grammar, ref CompiledGrammar compiled) @trusted {
	bool allDefined = true;
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		const rule = &grammar.rules[i];
		if (fp.string.size(rule.hookName) > 0) {
			if (findHookByName(grammar, fp.string.slice(rule.hookName)) == noHook) {
				cast(void) pushWarning(compiled, WarningKind.undefinedHook, cast(RuleId) i, invalidExpr, "rule references an unregistered @hook");
				allDefined = false;
			}
			continue;
		}
		if (rule.bodyExpr == invalidExpr) {
			cast(void) pushWarning(compiled, WarningKind.undefinedRule, cast(RuleId) i, invalidExpr, "rule has no body expression");
			allDefined = false;
		}
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.expressions)) {
		const node = grammar.expressions[i];
		if (node.kind == ExprKind.namedHook && findHookByName(grammar, fp.string.slice(grammar.hookNames[node.first])) == noHook) {
			cast(void) pushWarning(compiled, WarningKind.undefinedHook, invalidRule, cast(ExprId) i, "expression references an unregistered @hook");
			allDefined = false;
		}
	}
	return allDefined;
}

private bool appendPrattRuleOp(ref Grammar grammar, RuleId targetRule, RuleId resultRuleId, uint literalIndex, ExprId operatorExpr, OperatorKind kind, PrattAnchorKind anchor, uint tierIndex, const(char)[] anchorName, WordBoundaryMode boundary) @trusted {
	PrattRuleOp entry;
	entry.targetRule = targetRule;
	entry.resultRuleId = resultRuleId;
	entry.literalIndex = literalIndex;
	entry.operatorExpr = operatorExpr;
	entry.tierIndex = tierIndex;
	entry.kind = kind;
	entry.boundary = boundary;
	entry.anchor = anchor;
	if (anchorName.length > 0) {
		std.typecons.Nullable!(fp.string.String) copied;
		copied = fp.string.clone(anchorName);
		if (copied.isNull) return false;
		entry.anchorName = copied.get;
	}
	return fp.dynarray.pushBack(grammar.prattRuleOps, entry);
}

private struct TierSlot {
	const(char)[] name;
	uint id = 0;
}

private bool insertTierSlot(ref fp.dynarray.DynamicArray!TierSlot tiers, size_t position, TierSlot slot) @trusted {
	if (!fp.dynarray.pushBack(tiers, slot)) return false;
	immutable count = fp.dynarray.size(tiers);
	foreach_reverse (i; position + 1 .. count)
		tiers[i] = tiers[i - 1];
	tiers[position] = slot;
	return true;
}

private size_t findTierSlotById(ref const fp.dynarray.DynamicArray!TierSlot tiers, uint tierId) @trusted {
	foreach (i; 0 .. fp.dynarray.size(tiers))
		if (tiers[i].id == tierId) return i;
	return fp.pointer.notFound;
}

private size_t findTierByAnchor(ref const Grammar grammar, ref const fp.dynarray.DynamicArray!TierSlot tiers, ref const fp.dynarray.DynamicArray!uint opTierIds, RuleId ownerRule, const(char)[] anchorName) @trusted {
	foreach (i; 0 .. fp.dynarray.size(tiers))
		if (tiers[i].name.length > 0 && tiers[i].name == anchorName) return i;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (entry.targetRule != ownerRule || opTierIds[i] == uint.max) continue;
		if (fp.string.equal(grammar.rules[entry.resultRuleId].name, anchorName))
			return findTierSlotById(tiers, opTierIds[i]);
	}
	return fp.pointer.notFound;
}

private bool resolvePrattTiers(ref const Grammar grammar, ref CompiledGrammar compiled, PrattId prattId, ref fp.dynarray.DynamicArray!TierSlot tiers, ref fp.dynarray.DynamicArray!uint opTierIds) @trusted {
	immutable ownerRule = grammar.prattSpecs[prattId].ownerRule;
	uint nextTierId = 0;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattTiers)) {
		if (grammar.prattTiers[i].prattId != prattId) continue;
		if (!fp.dynarray.pushBack(tiers, TierSlot(fp.string.slice(grammar.prattTiers[i].name), cast(uint) i))) return false;
		if (cast(uint) i >= nextTierId) nextTierId = cast(uint) i + 1;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (entry.targetRule == ownerRule && entry.anchor == PrattAnchorKind.inlineTier)
			opTierIds[i] = entry.tierIndex;
	}
	bool progress = true;
	while (progress) {
		progress = false;
		foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
			const entry = &grammar.prattRuleOps[i];
			if (entry.targetRule != ownerRule || opTierIds[i] != uint.max) continue;
			if (!placeExtensionOp(grammar, tiers, opTierIds, ownerRule, i, nextTierId, progress)) return false;
		}
	}
	bool ok = true;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (entry.targetRule == ownerRule && opTierIds[i] == uint.max) {
			cast(void) pushWarning(compiled, WarningKind.invalidPratt, entry.resultRuleId, invalidExpr, "Pratt extension references an unknown tier or operator anchor");
			ok = false;
		}
	}
	return ok;
}

private bool placeExtensionOp(ref const Grammar grammar, ref fp.dynarray.DynamicArray!TierSlot tiers, ref fp.dynarray.DynamicArray!uint opTierIds, RuleId ownerRule, size_t opIndex, ref uint nextTierId, ref bool progress) @trusted {
	const entry = &grammar.prattRuleOps[opIndex];
	final switch (entry.anchor) {
		case PrattAnchorKind.inlineTier:
			return true;
		case PrattAnchorKind.top:
			immutable newId = nextTierId++;
			if (!insertTierSlot(tiers, 0, TierSlot(null, newId))) return false;
			opTierIds[opIndex] = newId;
			progress = true;
			return true;
		case PrattAnchorKind.bottom:
			immutable newId = nextTierId++;
			if (!fp.dynarray.pushBack(tiers, TierSlot(null, newId))) return false;
			opTierIds[opIndex] = newId;
			progress = true;
			return true;
		case PrattAnchorKind.sameAs:
			immutable pos = findTierByAnchor(grammar, tiers, opTierIds, ownerRule, fp.string.slice(entry.anchorName));
			if (pos == fp.pointer.notFound) return true;
			opTierIds[opIndex] = tiers[pos].id;
			progress = true;
			return true;
		case PrattAnchorKind.above:
			immutable pos = findTierByAnchor(grammar, tiers, opTierIds, ownerRule, fp.string.slice(entry.anchorName));
			if (pos == fp.pointer.notFound) return true;
			immutable newId = nextTierId++;
			if (!insertTierSlot(tiers, pos, TierSlot(null, newId))) return false;
			opTierIds[opIndex] = newId;
			progress = true;
			return true;
		case PrattAnchorKind.below:
			immutable pos = findTierByAnchor(grammar, tiers, opTierIds, ownerRule, fp.string.slice(entry.anchorName));
			if (pos == fp.pointer.notFound) return true;
			immutable newId = nextTierId++;
			if (!insertTierSlot(tiers, pos + 1, TierSlot(null, newId))) return false;
			opTierIds[opIndex] = newId;
			progress = true;
			return true;
	}
}

private void assignTierPowers(OperatorKind kind, ubyte basePower, ref ubyte leftPower, ref ubyte rightPower) {
	final switch (kind) {
		case OperatorKind.prefix:
			leftPower = 0;
			rightPower = basePower;
			return;
		case OperatorKind.postfix:
			leftPower = basePower;
			rightPower = 0;
			return;
		case OperatorKind.infixLeft:
		case OperatorKind.infixNonAssoc:
			leftPower = basePower;
			rightPower = cast(ubyte)(basePower + 1);
			return;
		case OperatorKind.infixRight:
		case OperatorKind.ternary:
			leftPower = basePower;
			rightPower = basePower;
			return;
	}
}

private bool operatorPrecedes(ref const CompiledGrammar compiled, in PrattOperator first, in PrattOperator second) @trusted {
	immutable firstLit = first.literalIndex != uint.max;
	immutable secondLit = second.literalIndex != uint.max;
	if (firstLit != secondLit) return firstLit;
	if (!firstLit) return false;
	return fp.string.size(compiled.literals[first.literalIndex]) > fp.string.size(compiled.literals[second.literalIndex]);
}

private void sortPrattOperatorsLongestFirst(ref CompiledGrammar compiled, uint start, uint count) @trusted {
	foreach (offset; 1 .. count) {
		immutable candidate = compiled.prattOperators[start + offset];
		size_t pos = offset;
		while (pos > 0 && operatorPrecedes(compiled, candidate, compiled.prattOperators[start + pos - 1])) {
			compiled.prattOperators[start + pos] = compiled.prattOperators[start + pos - 1];
			pos--;
		}
		compiled.prattOperators[start + pos] = candidate;
	}
}

private bool compileSinglePrattSpec(ref const Grammar grammar, ref CompiledGrammar compiled, PrattId prattId, ref fp.dynarray.DynamicArray!uint opTierIds) @trusted {
	fp.dynarray.DynamicArray!TierSlot tiers;
	scope(exit) fp.dynarray.free(tiers);
	if (!resolvePrattTiers(grammar, compiled, prattId, tiers, opTierIds)) return false;

	immutable tierCount = fp.dynarray.size(tiers);
	if (tierCount > 120) {
		cast(void) pushWarning(compiled, WarningKind.invalidPratt, grammar.prattSpecs[prattId].ownerRule, invalidExpr, "Pratt rule exceeds maximum 120 precedence tiers");
		return false;
	}
	immutable outStart = cast(uint) fp.dynarray.size(compiled.prattOperators);
	const baseSpec = grammar.prattSpecs[prattId];
	foreach (i; 0 .. baseSpec.operatorCount) {
		if (!fp.dynarray.pushBack(compiled.prattOperators, grammar.prattOperators[baseSpec.operatorStart + i])) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (entry.targetRule != baseSpec.ownerRule || opTierIds[i] == uint.max) continue;
		immutable slotIndex = findTierSlotById(tiers, opTierIds[i]);
		if (slotIndex == fp.pointer.notFound) continue;
		immutable basePower = cast(ubyte)((tierCount - slotIndex) * 2);
		PrattOperator resolved;
		resolved.literalIndex = entry.literalIndex;
		resolved.operatorExpr = entry.operatorExpr;
		resolved.resultRuleId = entry.resultRuleId;
		resolved.kind = entry.kind;
		resolved.boundary = entry.boundary;
		assignTierPowers(entry.kind, basePower, resolved.leftPower, resolved.rightPower);
		if (!fp.dynarray.pushBack(compiled.prattOperators, resolved)) return false;
	}
	immutable outCount = cast(uint) fp.dynarray.size(compiled.prattOperators) - outStart;
	if (outCount > maxPrattOperators) {
		cast(void) pushWarning(compiled, WarningKind.invalidPratt, baseSpec.ownerRule, invalidExpr, "Pratt rule exceeds operator limit");
		return false;
	}
	sortPrattOperatorsLongestFirst(compiled, outStart, outCount);
	compiled.prattSpecs[prattId].operatorStart = outStart;
	compiled.prattSpecs[prattId].operatorCount = outCount;
	if (baseSpec.triviaMode == PrattTriviaMode.useGrammarTrivia)
		compiled.prattSpecs[prattId].triviaRule = grammar.triviaRule;
	return true;
}

private bool compilePrattTables(ref const Grammar grammar, ref CompiledGrammar compiled) @trusted {
	bool allValid = true;
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		const entry = &grammar.prattRuleOps[i];
		if (findPrattForRule(grammar, entry.targetRule) == invalidPratt) {
			cast(void) pushWarning(compiled, WarningKind.invalidPratt, entry.resultRuleId, invalidExpr, "Pratt extension targets a rule without @pratt");
			allValid = false;
		}
	}
	if (!allValid) return false;

	immutable opCount = fp.dynarray.size(grammar.prattRuleOps);
	fp.dynarray.DynamicArray!uint opTierIds;
	scope(exit) fp.dynarray.free(opTierIds);
	if (opCount > 0) {
		if (fp.dynarray.growToSize(opTierIds, opCount) is null) return false;
		foreach (i; 0 .. opCount) opTierIds[i] = uint.max;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.prattSpecs)) {
		if (!compileSinglePrattSpec(grammar, compiled, cast(PrattId) i, opTierIds)) return false;
	}
	return true;
}

private void addUtf8LeadBytes(ref ByteSet set, uint low, uint high) {
	if (low <= 0x7F) {
		immutable asciiHigh = high < 0x7F ? high : 0x7F;
		byteSetAddRange(set, cast(ubyte) low, cast(ubyte) asciiHigh);
	}
	if (high >= 0x80 && low <= 0x7FF) byteSetAddRange(set, 0xC2, 0xDF);
	if (high >= 0x800 && low <= 0xFFFF) byteSetAddRange(set, 0xE0, 0xEF);
	if (high >= 0x10000) byteSetAddRange(set, 0xF0, 0xF4);
}

private ByteSet charClassFirst(ref const Grammar grammar, uint classIndex) @trusted {
	ByteSet result;
	const span = grammar.charClasses[classIndex];
	if (span.negation == NegationMode.negated) {
		result.bits[0] = span.asciiBits[0];
		result.bits[1] = span.asciiBits[1];
		byteSetAddRange(result, 0xC2, 0xF4);
		return result;
	}
	foreach (i; 0 .. span.count) {
		immutable range = grammar.charRanges[span.start + i];
		addUtf8LeadBytes(result, range[0], range[1]);
	}
	if ((span.unicodePosMask | span.unicodeNegMask) != 0) {
		immutable leads = fp.string.unicode.utf8LeadByteMask(span.unicodePosMask, span.unicodeNegMask);
		foreach (word; 0 .. 4)
			result.bits[word] |= leads[word];
	}
	return result;
}

private ByteSet reservedWordFirst(ref const Grammar grammar) @trusted {
	ByteSet result;
	foreach (i; 0 .. fp.dynarray.size(grammar.reservedKeywords)) {
		const word = fp.string.slice(grammar.reservedKeywords[i]);
		if (word.length > 0) byteSetAdd(result, cast(ubyte) word[0]);
	}
	return result;
}

private ByteSet prattFirst(ref const Grammar grammar, ref const CompiledGrammar compiled, uint prattIndex, const(ByteSet)[] slotFirsts) @trusted {
	const spec = compiled.prattSpecs[prattIndex];
	ByteSet result = compiled.rules[spec.atomRule].firstSet;
	foreach (i; 0 .. spec.operatorCount) {
		const entry = compiled.prattOperators[spec.operatorStart + i];
		if (entry.kind != OperatorKind.prefix) continue;
		if (entry.literalIndex != uint.max) {
			const text = fp.string.slice(compiled.literals[entry.literalIndex]);
			if (text.length > 0) byteSetAdd(result, cast(ubyte) text[0]);
		} else if (entry.operatorExpr != invalidExpr) {
			immutable opSet = exprFirst(grammar, compiled, entry.operatorExpr, 1, slotFirsts);
			cast(void) byteSetUnionBytes(result, opSet);
		}
	}
	return result;
}

private ByteSet exprSequenceFirst(ref const Grammar grammar, ref const CompiledGrammar compiled, const ExprNode node, size_t depth, const(ByteSet)[] slotFirsts) @trusted {
	ByteSet result;
	result.nullable = true;
	ulong[4] excludedBits = [0, 0, 0, 0];
	ulong[4] requiredBits = [ulong.max, ulong.max, ulong.max, ulong.max];
	bool hasRequired = false;
	bool excludeEof = false;
	foreach (i; 0 .. node.second) {
		immutable childId = grammar.children[node.first + i];
		const childNode = grammar.expressions[childId];
		if (result.nullable && childNode.kind == ExprKind.notPredicate) {
			immutable litByte = singleByteLiteral(grammar, childNode.first);
			if (litByte >= 0) {
				excludedBits[litByte >> 6] |= 1UL << (litByte & 63);
			} else {
				const negTarget = grammar.expressions[childNode.first];
				if (negTarget.kind == ExprKind.charClass) {
					const span = grammar.charClasses[negTarget.first];
					if (span.negation == NegationMode.positive) {
						excludedBits[0] |= span.asciiBits[0];
						excludedBits[1] |= span.asciiBits[1];
					}
				}
			}
		} else if (result.nullable && childNode.kind == ExprKind.andPredicate) {
			immutable predSet = exprFirst(grammar, compiled, childNode.first, depth + 1, slotFirsts);
			if (!predSet.nullable) {
				hasRequired = true;
				foreach (wordIndex; 0 .. 4) requiredBits[wordIndex] &= predSet.bits[wordIndex];
				if (!predSet.matchesEof) excludeEof = true;
			}
		}
		immutable childSet = exprFirst(grammar, compiled, childId, depth + 1, slotFirsts);
		cast(void) byteSetUnionBytes(result, childSet);
		if (!childSet.nullable) {
			result.nullable = false;
			break;
		}
	}
	foreach (wordIndex; 0 .. 4) {
		result.bits[wordIndex] &= ~excludedBits[wordIndex];
		if (hasRequired) result.bits[wordIndex] &= requiredBits[wordIndex];
	}
	if (excludeEof) result.matchesEof = false;
	return result;
}

private ByteSet exprLeafFirst(ref const Grammar grammar, ref const CompiledGrammar compiled, const ExprNode node, const(ByteSet)[] slotFirsts) @trusted {
	ByteSet result;
	switch (node.kind) {
		case ExprKind.empty:
		case ExprKind.cut:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.layoutOp:
			result.nullable = true;
			return result;
		case ExprKind.anyChar:
		case ExprKind.lexicalHook:
		case ExprKind.namedHook:
			byteSetAddRange(result, 0, 255);
			return result;
		case ExprKind.reservedWord:
			return reservedWordFirst(grammar);
		case ExprKind.backref:
			if (node.first < slotFirsts.length) return slotFirsts[node.first];
			byteSetAddRange(result, 0, 255);
			return result;
		case ExprKind.literal:
			const text = fp.string.slice(grammar.literals[node.first]);
			if (text.length == 0) result.nullable = true;
			else byteSetAdd(result, cast(ubyte) text[0]);
			return result;
		case ExprKind.charClass:
			return charClassFirst(grammar, node.first);
		case ExprKind.ruleRef:
			return compiled.rules[node.first].firstSet;
		case ExprKind.pratt:
			return prattFirst(grammar, compiled, node.first, slotFirsts);
		default:
			return result;
	}
}

// bounded: depth is capped at `maxExpressionDepth`
private ByteSet exprFirst(ref const Grammar grammar, ref const CompiledGrammar compiled, ExprId exprId, size_t depth, const(ByteSet)[] slotFirsts = null) @trusted {
	ByteSet result;
	if (exprId == invalidExpr) return result;
	if (depth >= maxExpressionDepth) {
		byteSetAddRange(result, 0, 255);
		result.nullable = true;
		return result;
	}
	const node = grammar.expressions[exprId];
	switch (node.kind) {
		case ExprKind.token:
		case ExprKind.oneOrMore:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
			return exprFirst(grammar, compiled, node.first, depth + 1, slotFirsts);
		case ExprKind.zeroOrMore:
		case ExprKind.optional:
			result = exprFirst(grammar, compiled, node.first, depth + 1, slotFirsts);
			result.nullable = true;
			return result;
		case ExprKind.recover:
			result = exprFirst(grammar, compiled, node.first, depth + 1, slotFirsts);
			immutable recoverySet = exprFirst(grammar, compiled, node.third, depth + 1, slotFirsts);
			cast(void) byteSetUnionBytes(result, recoverySet);
			result.nullable = result.nullable || recoverySet.nullable;
			return result;
		case ExprKind.sequence:
			return exprSequenceFirst(grammar, compiled, node, depth, slotFirsts);
		case ExprKind.choice:
			foreach (i; 0 .. node.second) {
				immutable childSet = exprFirst(grammar, compiled, grammar.children[node.first + i], depth + 1, slotFirsts);
				cast(void) byteSetUnionBytes(result, childSet);
				if (childSet.nullable) result.nullable = true;
			}
			return result;
		default:
			return exprLeafFirst(grammar, compiled, node, slotFirsts);
	}
}

private bool computeFirstSets(ref const Grammar grammar, ref CompiledGrammar compiled, ref fp.dynarray.DynamicArray!ByteSet slotFirsts) @trusted {
	immutable slotCount = fp.dynarray.size(grammar.captureSlots);
	fp.dynarray.DynamicArray!ubyte slotCaptured;
	scope(exit) fp.dynarray.free(slotCaptured);
	if (slotCount > 0) {
		if (fp.dynarray.growToSize(slotFirsts, slotCount) is null) return false;
		if (fp.dynarray.growToSize(slotCaptured, slotCount) is null) return false;
		foreach (slotIndex; 0 .. slotCount) {
			slotFirsts[slotIndex] = ByteSet.init;
			slotCaptured[slotIndex] = 0;
		}
		foreach (i; 0 .. fp.dynarray.size(grammar.expressions)) {
			const expr = grammar.expressions[i];
			if (expr.kind == ExprKind.capture) slotCaptured[expr.second] = 1;
		}
	}
	const slotsSlice = fp.dynarray.slice(slotFirsts);
	foreach (iteration; 0 .. maxFixpointIterations) {
		bool changed = false;
		foreach (i; 0 .. fp.dynarray.size(grammar.expressions)) {
			const expr = grammar.expressions[i];
			if (expr.kind != ExprKind.capture) continue;
			immutable capFirst = exprFirst(grammar, compiled, expr.first, 0, slotsSlice);
			if (byteSetUnionBytes(slotFirsts[expr.second], capFirst)) changed = true;
			if (capFirst.nullable && !slotFirsts[expr.second].nullable) {
				slotFirsts[expr.second].nullable = true;
				changed = true;
			}
		}
		foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
			const rule = &grammar.rules[i];
			ByteSet computed;
			if (fp.string.size(rule.hookName) > 0) byteSetAddRange(computed, 0, 255);
			else computed = exprFirst(grammar, compiled, rule.bodyExpr, 0, slotsSlice);
			if (byteSetUnionBytes(compiled.rules[i].firstSet, computed)) changed = true;
			if (computed.nullable && !compiled.rules[i].firstSet.nullable) {
				compiled.rules[i].firstSet.nullable = true;
				changed = true;
			}
		}
		if (!changed) break;
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.expressions)) {
		const expr = grammar.expressions[i];
		if (expr.kind == ExprKind.backref && expr.first < slotCount && slotCaptured[expr.first] == 0)
			cast(void) pushWarning(compiled, WarningKind.unboundBackref, invalidRule, cast(ExprId) i, "backreference targets a capture slot that is never captured");
	}
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool reachesLeftRule(ref const Grammar grammar, ref const CompiledGrammar compiled, ExprId exprId, RuleId target, ref fp.dynarray.DynamicArray!ubyte visited, const(ByteSet)[] slotFirsts, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return false;
	const node = grammar.expressions[exprId];
	switch (node.kind) {
		case ExprKind.ruleRef:
			if (node.first == target) return true;
			if (visited[node.first] != 0) return false;
			visited[node.first] = 1;
			return reachesLeftRule(grammar, compiled, grammar.rules[node.first].bodyExpr, target, visited, slotFirsts, depth + 1);
		case ExprKind.pratt:
			immutable atom = grammar.prattSpecs[node.first].atomRule;
			if (atom == target) return true;
			if (visited[atom] != 0) return false;
			visited[atom] = 1;
			return reachesLeftRule(grammar, compiled, grammar.rules[atom].bodyExpr, target, visited, slotFirsts, depth + 1);
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.optional:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.recover:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
			return reachesLeftRule(grammar, compiled, node.first, target, visited, slotFirsts, depth + 1);
		case ExprKind.sequence:
			foreach (i; 0 .. node.second) {
				immutable childId = grammar.children[node.first + i];
				if (reachesLeftRule(grammar, compiled, childId, target, visited, slotFirsts, depth + 1)) return true;
				if (!exprFirst(grammar, compiled, childId, 0, slotFirsts).nullable) break;
			}
			return false;
		case ExprKind.choice:
			foreach (i; 0 .. node.second) {
				if (reachesLeftRule(grammar, compiled, grammar.children[node.first + i], target, visited, slotFirsts, depth + 1))
					return true;
			}
			return false;
		default:
			return false;
	}
}

private bool checkLeftRecursion(ref const Grammar grammar, ref CompiledGrammar compiled, const(ByteSet)[] slotFirsts) @trusted {
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	fp.dynarray.DynamicArray!ubyte visited;
	scope(exit) fp.dynarray.free(visited);
	if (fp.dynarray.growToSize(visited, ruleCount) is null) return false;
	bool clean = true;
	foreach (i; 0 .. ruleCount) {
		if (fp.string.size(grammar.rules[i].hookName) > 0) continue;
		foreach (j; 0 .. ruleCount) visited[j] = 0;
		if (reachesLeftRule(grammar, compiled, grammar.rules[i].bodyExpr, cast(RuleId) i, visited, slotFirsts, 0)) {
			cast(void) pushWarning(compiled, WarningKind.leftRecursion, cast(RuleId) i, grammar.rules[i].bodyExpr, "rule is left-recursive");
			clean = false;
		}
	}
	return clean;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool propagateFollow(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId exprId, ByteSet afterSet, const(ByteSet)[] slotFirsts, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return false;
	const node = grammar.expressions[exprId];
	bool changed = false;
	switch (node.kind) {
		case ExprKind.ruleRef:
			return byteSetUnionBytes(compiled.rules[node.first].followSet, afterSet);
		case ExprKind.pratt:
			const spec = compiled.prattSpecs[node.first];
			ByteSet atomAfter = afterSet;
			foreach (i; 0 .. spec.operatorCount) {
				const entry = compiled.prattOperators[spec.operatorStart + i];
				if (entry.kind == OperatorKind.prefix) continue;
				if (entry.literalIndex != uint.max) {
					const text = fp.string.slice(compiled.literals[entry.literalIndex]);
					if (text.length > 0) byteSetAdd(atomAfter, cast(ubyte) text[0]);
				}
			}
			return byteSetUnionBytes(compiled.rules[spec.atomRule].followSet, atomAfter);
		case ExprKind.optional:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
			return propagateFollow(grammar, compiled, node.first, afterSet, slotFirsts, depth + 1);
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
			ByteSet loopAfter = afterSet;
			cast(void) byteSetUnionBytes(loopAfter, exprFirst(grammar, compiled, node.first, 0, slotFirsts));
			return propagateFollow(grammar, compiled, node.first, loopAfter, slotFirsts, depth + 1);
		case ExprKind.recover:
			if (propagateFollow(grammar, compiled, node.first, afterSet, slotFirsts, depth + 1)) changed = true;
			if (propagateFollow(grammar, compiled, node.third, afterSet, slotFirsts, depth + 1)) changed = true;
			return changed;
		case ExprKind.choice:
			foreach (i; 0 .. node.second) {
				if (propagateFollow(grammar, compiled, grammar.children[node.first + i], afterSet, slotFirsts, depth + 1))
					changed = true;
			}
			return changed;
		case ExprKind.sequence:
			ByteSet trailing = afterSet;
			foreach_reverse (i; 0 .. node.second) {
				immutable childId = grammar.children[node.first + i];
				if (propagateFollow(grammar, compiled, childId, trailing, slotFirsts, depth + 1)) changed = true;
				immutable childFirst = exprFirst(grammar, compiled, childId, 0, slotFirsts);
				if (childFirst.nullable) cast(void) byteSetUnionBytes(trailing, childFirst);
				else trailing = childFirst;
			}
			return changed;
		default:
			return false;
	}
}

private void computeFollowSets(ref const Grammar grammar, ref CompiledGrammar compiled, const(ByteSet)[] slotFirsts) @trusted {
	compiled.rules[grammar.startRule].followSet.matchesEof = true;
	foreach (iteration; 0 .. maxFixpointIterations) {
		bool changed = false;
		foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
			if (fp.string.size(grammar.rules[i].hookName) > 0) continue;
			immutable ruleFollow = compiled.rules[i].followSet;
			if (propagateFollow(grammar, compiled, grammar.rules[i].bodyExpr, ruleFollow, slotFirsts, 0))
				changed = true;
		}
		if (!changed) break;
	}
}

// An explicit token matches exactly what its inner expression matches, so checks on matched text look through it.
private ExprId unwrapToken(ref const Grammar grammar, ExprId exprId) @trusted {
	const node = grammar.expressions[exprId];
	return node.kind == ExprKind.token ? node.first : exprId;
}

private const(char)[] leadingLiteral(ref const Grammar grammar, ExprId exprId) @trusted {
	const node = grammar.expressions[unwrapToken(grammar, exprId)];
	if (node.kind == ExprKind.literal) return fp.string.slice(grammar.literals[node.first]);
	if (node.kind == ExprKind.sequence && node.second > 0) {
		const head = grammar.expressions[unwrapToken(grammar, grammar.children[node.first])];
		if (head.kind == ExprKind.literal) return fp.string.slice(grammar.literals[head.first]);
	}
	return null;
}

private bool isKeywordLiteral(const(char)[] text) {
	if (text.length < 2) return false;
	foreach (character; text) {
		if (!fp.string.ascii.isLetter(character) && character != '_') return false;
	}
	return true;
}

private bool sequenceHasCut(ref const Grammar grammar, ExprId exprId) @trusted {
	const node = grammar.expressions[exprId];
	if (node.kind == ExprKind.cut) return true;
	if (node.kind != ExprKind.sequence) return false;
	foreach (i; 0 .. node.second) {
		const item = grammar.expressions[grammar.children[node.first + i]];
		if (item.kind == ExprKind.cut) return true;
	}
	return false;
}

// bounded: depth is capped at `maxExpressionDepth`
private void lintExpr(ref const Grammar grammar, ref CompiledGrammar compiled, RuleId ruleId, ExprId exprId, const(ByteSet)[] slotFirsts, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return;
	const node = grammar.expressions[exprId];
	if (node.kind == ExprKind.choice) {
		lintChoiceNode(grammar, compiled, ruleId, exprId, node, slotFirsts);
		foreach (i; 0 .. node.second)
			lintExpr(grammar, compiled, ruleId, grammar.children[node.first + i], slotFirsts, depth + 1);
		return;
	}
	if (node.kind == ExprKind.sequence) {
		foreach (i; 0 .. node.second)
			lintExpr(grammar, compiled, ruleId, grammar.children[node.first + i], slotFirsts, depth + 1);
		return;
	}
	if (node.kind == ExprKind.zeroOrMore || node.kind == ExprKind.oneOrMore || node.kind == ExprKind.optional || node.kind == ExprKind.token || node.kind == ExprKind.andPredicate || node.kind == ExprKind.notPredicate || node.kind == ExprKind.capture || node.kind == ExprKind.contextScope || node.kind == ExprKind.field) {
		lintExpr(grammar, compiled, ruleId, node.first, slotFirsts, depth + 1);
	} else if (node.kind == ExprKind.recover) {
		lintExpr(grammar, compiled, ruleId, node.first, slotFirsts, depth + 1);
		lintExpr(grammar, compiled, ruleId, node.third, slotFirsts, depth + 1);
	}
}

private void lintChoiceNode(ref const Grammar grammar, ref CompiledGrammar compiled, RuleId ruleId, ExprId exprId, const ExprNode node, const(ByteSet)[] slotFirsts) @trusted {
	foreach (i; 0 .. node.second) {
		immutable firstId = grammar.children[node.first + i];
		immutable firstSet = exprFirst(grammar, compiled, firstId, 0, slotFirsts);
		if (firstSet.nullable && i + 1 < node.second)
			cast(void) pushWarning(compiled, WarningKind.unreachableAlternative, ruleId, exprId, "nullable alternative shadows later choices");
		const firstLit = leadingLiteral(grammar, firstId);
		if (firstLit.length > 0) {
			foreach (j; i + 1 .. node.second) {
				const laterLit = leadingLiteral(grammar, grammar.children[node.first + j]);
				if (laterLit.length > firstLit.length && fp.string.startsWith(laterLit, firstLit))
					cast(void) pushWarning(compiled, WarningKind.prefixShadowing, ruleId, exprId, "shorter literal prefix shadows a longer alternative");
			}
			const firstNode = grammar.expressions[firstId];
			if (firstNode.kind == ExprKind.sequence && firstNode.second >= 2 && isKeywordLiteral(firstLit) && !sequenceHasCut(grammar, firstId))
				cast(void) pushWarning(compiled, WarningKind.uncommittedKeyword, ruleId, firstId, "keyword-led alternative has no cut commit point");
		}
	}
}

private void lintChoices(ref const Grammar grammar, ref CompiledGrammar compiled, const(ByteSet)[] slotFirsts) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		if (fp.string.size(grammar.rules[i].hookName) > 0) continue;
		lintExpr(grammar, compiled, cast(RuleId) i, grammar.rules[i].bodyExpr, slotFirsts, 0);
	}
}

private bool emitInstruction(ref CompiledGrammar compiled, OpCode opcode, uint operand = 0, ushort aux = 0, ubyte flags = 0) @trusted {
	static assert(Instruction.sizeof == 8, "Instruction fits in a single 64-bit load");
	if (fp.dynarray.size(compiled.code) >= maxExprCount * 4) return false;
	return fp.dynarray.pushBack(compiled.code, Instruction(operand, aux, opcode, flags));
}

private bool byteSetIsUniversal(ByteSet set) {
	return set.bits[0] == ulong.max && set.bits[1] == ulong.max && set.bits[2] == ulong.max && set.bits[3] == ulong.max;
}

private uint addFirstMask(ref CompiledGrammar compiled, ByteSet mask) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.firstMasks)) {
		const existing = compiled.firstMasks[i];
		if (existing.bits == mask.bits && existing.matchesEof == mask.matchesEof)
			return cast(uint) i;
	}
	immutable index = cast(uint) fp.dynarray.size(compiled.firstMasks);
	if (!fp.dynarray.pushBack(compiled.firstMasks, mask)) return uint.max;
	return index;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool exprStartsWithSideEffect(ref const Grammar grammar, ref const CompiledGrammar compiled, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return true;
	const node = grammar.expressions[exprId];
	switch (node.kind) {
		case ExprKind.cut:
		case ExprKind.labeledFail:
		case ExprKind.recover:
		case ExprKind.failMessage:
		case ExprKind.layoutOp:
			return true;
		case ExprKind.ruleRef:
			const target = &grammar.rules[node.first];
			if (target.recoveryExpr != invalidExpr || target.layoutScope != LayoutScopeKind.none || target.flagScopeMode != FlagScopeMode.none) return true;
			if (fp.string.size(target.hookName) > 0) return false;
			return exprStartsWithSideEffect(grammar, compiled, target.bodyExpr, depth + 1);
		case ExprKind.token:
		case ExprKind.oneOrMore:
		case ExprKind.zeroOrMore:
		case ExprKind.optional:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
			return exprStartsWithSideEffect(grammar, compiled, node.first, depth + 1);
		case ExprKind.sequence:
			foreach (i; 0 .. node.second) {
				immutable childId = grammar.children[node.first + i];
				if (exprStartsWithSideEffect(grammar, compiled, childId, depth + 1)) return true;
				if (!exprFirst(grammar, compiled, childId, 0).nullable) return false;
			}
			return false;
		case ExprKind.choice:
			foreach (i; 0 .. node.second)
				if (exprStartsWithSideEffect(grammar, compiled, grammar.children[node.first + i], depth + 1)) return true;
			return false;
		default:
			return false;
	}
}

private std.typecons.Nullable!ByteSet canGuardFirst(ref const Grammar grammar, ref const CompiledGrammar compiled, ExprId exprId) @trusted {
	immutable mask = exprFirst(grammar, compiled, exprId, 0);
	if (mask.nullable || mask.matchesEof) return typeof(return).init;
	if (byteSetEmpty(mask) || byteSetIsUniversal(mask)) return typeof(return).init;
	if (exprStartsWithSideEffect(grammar, compiled, exprId, 0)) return typeof(return).init;
	return typeof(return)(mask);
}

private struct CodepointCollector {
	fp.dynarray.DynamicArray!(uint[2]) ranges;
	ushort unicodePosMask = 0;
	ushort unicodeNegMask = 0;
}

// bounded: depth is capped at 8 inline-rule hops
private bool collectSingleCodepointRanges(ref const Grammar grammar, ExprId exprId, bool insideToken, size_t depth, ref CodepointCollector collector) @trusted {
	if (exprId == invalidExpr || depth >= 8) return false;
	const node = grammar.expressions[exprId];
	if (node.kind == ExprKind.charClass) {
		const span = grammar.charClasses[node.first];
		if (span.negation != NegationMode.positive) return false;
		collector.unicodePosMask |= span.unicodePosMask;
		collector.unicodeNegMask |= span.unicodeNegMask;
		foreach (i; 0 .. span.count)
			if (!fp.dynarray.pushBack(collector.ranges, grammar.charRanges[span.start + i])) return false;
		return true;
	}
	if (node.kind == ExprKind.literal) {
		const text = fp.string.slice(grammar.literals[node.first]);
		if (text.length == 0) return false;
		size_t next = 0;
		immutable decoded = fp.string.utf.decode(text, next);
		if (!decoded.valid || next != text.length) return false;
		uint[2] single = [decoded.codepoint, decoded.codepoint];
		return fp.dynarray.pushBack(collector.ranges, single);
	}
	if (node.kind == ExprKind.ruleRef) {
		const target = &grammar.rules[node.first];
		if ((target.role == RuleRole.inlined || insideToken) && target.recoveryExpr == invalidExpr)
			return collectSingleCodepointRanges(grammar, target.bodyExpr, insideToken, depth + 1, collector);
		return false;
	}
	if (node.kind == ExprKind.choice) {
		foreach (i; 0 .. node.second)
			if (!collectSingleCodepointRanges(grammar, grammar.children[node.first + i], insideToken, depth + 1, collector))
				return false;
		return node.second > 0;
	}
	return false;
}

private uint tryBuildMergedCharClass(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode choiceNode, bool insideToken, size_t depth) @trusted {
	if (choiceNode.second < 2) return uint.max;
	CodepointCollector collector;
	scope(exit) fp.dynarray.free(collector.ranges);
	foreach (i; 0 .. choiceNode.second) {
		if (!collectSingleCodepointRanges(grammar, grammar.children[choiceNode.first + i], insideToken, depth + 1, collector))
			return uint.max;
	}
	if (fp.dynarray.size(collector.ranges) == 0 && (collector.unicodePosMask | collector.unicodeNegMask) == 0) return uint.max;
	if (fp.dynarray.size(collector.ranges) > 1)
		std.algorithm.sorting.sort!compareCodepointRange(fp.dynarray.slice(collector.ranges));

	immutable startIndex = cast(uint) fp.dynarray.size(compiled.charRanges);
	uint mergedCount = 0;
	foreach (i; 0 .. fp.dynarray.size(collector.ranges)) {
		immutable next = collector.ranges[i];
		if (mergedCount > 0 && next[0] <= compiled.charRanges[startIndex + mergedCount - 1][1] + 1) {
			if (next[1] > compiled.charRanges[startIndex + mergedCount - 1][1])
				compiled.charRanges[startIndex + mergedCount - 1][1] = next[1];
			continue;
		}
		if (!fp.dynarray.pushBack(compiled.charRanges, next)) {
			cast(void) fp.dynarray.resize(compiled.charRanges, startIndex);
			return uint.max;
		}
		++mergedCount;
	}
	immutable classIndex = cast(uint) fp.dynarray.size(compiled.charClasses);
	const merged = fp.dynarray.slice(compiled.charRanges)[startIndex .. startIndex + mergedCount];
	if (!fp.dynarray.pushBack(compiled.charClasses, makeCharClassSpan(merged, startIndex, NegationMode.positive, collector.unicodePosMask, collector.unicodeNegMask))) {
		cast(void) fp.dynarray.resize(compiled.charRanges, startIndex);
		return uint.max;
	}
	return classIndex;
}

// bounded: depth is capped at 8 hops
private bool collectFlattenedChoiceAlts(ref const Grammar grammar, ExprId exprId, bool insideToken, ref fp.dynarray.DynamicArray!ExprId alts, size_t depth) @trusted {
	if (exprId == invalidExpr) return true;
	const node = grammar.expressions[exprId];
	if (node.kind == ExprKind.choice && depth < 8) {
		foreach (i; 0 .. node.second) {
			if (!collectFlattenedChoiceAlts(grammar, grammar.children[node.first + i], insideToken, alts, depth + 1))
				return false;
		}
		return true;
	}
	if (node.kind == ExprKind.ruleRef && depth < 8) {
		const target = &grammar.rules[node.first];
		if ((target.role == RuleRole.inlined || insideToken) && target.recoveryExpr == invalidExpr && target.actionKind == ActionKind.none && target.bodyExpr != invalidExpr) {
			if (grammar.expressions[target.bodyExpr].kind == ExprKind.choice)
				return collectFlattenedChoiceAlts(grammar, target.bodyExpr, insideToken, alts, depth + 1);
		}
	}
	return fp.dynarray.pushBack(alts, exprId);
}

private bool canUsePredictAlts(ref const Grammar grammar, ref const CompiledGrammar compiled, const(ExprId)[] alts) @trusted {
	if (alts.length < 2) return false;
	ByteSet combined;
	foreach (childId; alts) {
		immutable childFirst = exprFirst(grammar, compiled, childId, 0);
		if (childFirst.nullable || byteSetEmpty(childFirst)) return false;
		if (byteSetIntersects(combined, childFirst)) return false;
		cast(void) byteSetUnionBytes(combined, childFirst);
	}
	return true;
}

private struct PartialPredictPlan {
	uint[257] slotMask;
	uint[16] uniqueMasks;
	size_t uniqueCount = 0;
	bool valid = false;
}

private size_t countMaskBits(uint mask) {
	size_t count = 0;
	while (mask != 0) {
		mask &= mask - 1;
		++count;
	}
	return count;
}

private PartialPredictPlan planPartialPredictAlts(ref const Grammar grammar, ref const CompiledGrammar compiled, const(ExprId)[] alts) @trusted {
	PartialPredictPlan plan;
	if (alts.length < 2 || alts.length > 32) return plan;
	if (alts.length == 2 && leadingTwoBytes(grammar, alts[0], 0) != uint.max) return plan;

	ByteSet[32] firsts;
	foreach (i, childId; alts) {
		firsts[i] = exprFirst(grammar, compiled, childId, 0);
		if (firsts[i].nullable || byteSetEmpty(firsts[i]) || exprStartsWithSideEffect(grammar, compiled, childId, 0))
			return plan;
	}
	size_t totalArmInstances = 0;
	bool hasSingleArmMask = false;
	foreach (slot; 0 .. 257) {
		uint mask = 0;
		foreach (i; 0 .. alts.length) {
			immutable matches = slot < 256 ? byteSetContains(firsts[i], cast(ubyte) slot) : firsts[i].matchesEof;
			if (matches) mask |= 1u << i;
		}
		plan.slotMask[slot] = mask;
		if (mask == 0) continue;
		bool seen = false;
		foreach (maskIndex; 0 .. plan.uniqueCount) {
			if (plan.uniqueMasks[maskIndex] == mask) {
				seen = true;
				break;
			}
		}
		if (!seen) {
			if (plan.uniqueCount >= plan.uniqueMasks.length) return PartialPredictPlan.init;
			plan.uniqueMasks[plan.uniqueCount++] = mask;
			immutable armCount = countMaskBits(mask);
			if (armCount == 1) hasSingleArmMask = true;
			totalArmInstances += armCount;
		}
	}
	plan.valid = plan.uniqueCount >= 2 && hasSingleArmMask && totalArmInstances <= alts.length * 2;
	return plan;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitPartialPredictAlts(ref const Grammar grammar, ref CompiledGrammar compiled, const(ExprId)[] alts, ref const PartialPredictPlan plan, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	immutable tableIndex = cast(uint) fp.dynarray.size(compiled.predictTables);
	if (!fp.dynarray.pushBack(compiled.predictTables, PredictTable.init)) return false;
	if (!emitInstruction(compiled, OpCode.predict, tableIndex)) return false;

	fp.dynarray.DynamicArray!uint endJumps;
	scope(exit) fp.dynarray.free(endJumps);
	foreach (maskIndex; 0 .. plan.uniqueCount) {
		immutable mask = plan.uniqueMasks[maskIndex];
		immutable branchPc = cast(uint) fp.dynarray.size(compiled.code);
		foreach (byteValue; 0 .. 256) {
			if (plan.slotMask[byteValue] == mask)
				compiled.predictTables[tableIndex].targets[byteValue] = branchPc;
		}
		if (plan.slotMask[256] == mask) compiled.predictTables[tableIndex].eofTarget = branchPc;

		ExprId[32] groupAlts;
		size_t groupCount = 0;
		foreach (i, childId; alts) {
			if ((mask & (1u << i)) != 0) groupAlts[groupCount++] = childId;
		}
		if (groupCount == 1) {
			if (!emitExpr(grammar, compiled, groupAlts[0], depth + 1, insideToken, inChoice, committedLabel)) return false;
		} else {
			if (!emitOrderedChoiceAlts(grammar, compiled, groupAlts[0 .. groupCount], depth + 1, insideToken, inChoice, uint.max, committedLabel)) return false;
		}
		if (maskIndex + 1 < plan.uniqueCount) {
			if (!fp.dynarray.pushBack(endJumps, cast(uint) fp.dynarray.size(compiled.code))) return false;
			if (!emitInstruction(compiled, OpCode.jump, 0)) return false;
		}
	}
	immutable endPc = cast(uint) fp.dynarray.size(compiled.code);
	foreach (i; 0 .. fp.dynarray.size(endJumps))
		compiled.code[endJumps[i]].operand = endPc;
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitPredictiveChoiceAlts(ref const Grammar grammar, ref CompiledGrammar compiled, const(ExprId)[] alts, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	immutable tableIndex = cast(uint) fp.dynarray.size(compiled.predictTables);
	if (!fp.dynarray.pushBack(compiled.predictTables, PredictTable.init)) return false;
	if (!emitInstruction(compiled, OpCode.predict, tableIndex)) return false;

	fp.dynarray.DynamicArray!uint endJumps;
	scope(exit) fp.dynarray.free(endJumps);
	foreach (i, childId; alts) {
		immutable branchPc = cast(uint) fp.dynarray.size(compiled.code);
		immutable childFirst = exprFirst(grammar, compiled, childId, 0);
		foreach (byteValue; 0 .. 256) {
			if (byteSetContains(childFirst, cast(ubyte) byteValue))
				compiled.predictTables[tableIndex].targets[byteValue] = branchPc;
		}
		if (childFirst.matchesEof) compiled.predictTables[tableIndex].eofTarget = branchPc;
		if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, inChoice, committedLabel)) return false;
		if (i + 1 < alts.length) {
			if (!fp.dynarray.pushBack(endJumps, cast(uint) fp.dynarray.size(compiled.code))) return false;
			if (!emitInstruction(compiled, OpCode.jump, 0)) return false;
		}
	}
	immutable endPc = cast(uint) fp.dynarray.size(compiled.code);
	foreach (i; 0 .. fp.dynarray.size(endJumps))
		compiled.code[endJumps[i]].operand = endPc;
	return true;
}

// bounded: depth is capped at 8 hops
private int leadingOneByte(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= 8) return -1;
	const node = grammar.expressions[unwrapToken(grammar, exprId)];
	if (node.kind == ExprKind.literal) {
		const text = fp.string.slice(grammar.literals[node.first]);
		return text.length > 0 ? cast(int)(cast(ubyte) text[0]) : -1;
	}
	if (node.kind == ExprKind.sequence && node.second > 0)
		return leadingOneByte(grammar, grammar.children[node.first], depth + 1);
	if (node.kind == ExprKind.ruleRef) {
		const target = &grammar.rules[node.first];
		if (target.recoveryExpr == invalidExpr)
			return leadingOneByte(grammar, target.bodyExpr, depth + 1);
	}
	return -1;
}

// bounded: depth is capped at 8 hops
private uint leadingTwoBytes(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= 8) return uint.max;
	const node = grammar.expressions[unwrapToken(grammar, exprId)];
	if (node.kind == ExprKind.literal) {
		const text = fp.string.slice(grammar.literals[node.first]);
		if (text.length < 2) return uint.max;
		return cast(uint)(cast(ubyte) text[0]) | (cast(uint)(cast(ubyte) text[1]) << 8);
	}
	if (node.kind == ExprKind.andPredicate)
		return leadingTwoBytes(grammar, node.first, depth + 1);
	if (node.kind == ExprKind.sequence && node.second > 0) {
		immutable firstId = grammar.children[node.first];
		immutable fromFirst = leadingTwoBytes(grammar, firstId, depth + 1);
		if (fromFirst != uint.max) return fromFirst;
		if (node.second >= 2) {
			immutable firstByte = singleByteLiteral(grammar, firstId);
			if (firstByte >= 0) {
				immutable secondByte = leadingOneByte(grammar, grammar.children[node.first + 1], depth + 1);
				if (secondByte >= 0) return cast(uint) firstByte | (cast(uint) secondByte << 8);
			}
		}
		return uint.max;
	}
	if (node.kind == ExprKind.ruleRef) {
		const target = &grammar.rules[node.first];
		if (target.recoveryExpr == invalidExpr)
			return leadingTwoBytes(grammar, target.bodyExpr, depth + 1);
	}
	return uint.max;
}

private struct FirstGuardResult {
	uint guardPc = noTarget;
	bool ok = true;
}

private int singleByteFromSet(const ByteSet set) {
	if (set.matchesEof) return -1;
	int found = -1;
	foreach (wordIndex; 0 .. 4) {
		ulong word = set.bits[wordIndex];
		if (word == 0) continue;
		if (found >= 0 || (word & (word - 1)) != 0) return -1;
		uint bit = 0;
		while ((word & 1UL) == 0) {
			word >>= 1;
			++bit;
		}
		found = cast(int)(wordIndex * 64 + bit);
	}
	return found;
}

private FirstGuardResult tryEmitTriviaByteGuard(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId exprId) @trusted {
	ExprId current = exprId;
	foreach (_; 0 .. 6) {
		const node = grammar.expressions[current];
		if (node.kind != ExprKind.ruleRef) break;
		const target = &grammar.rules[node.first];
		if (target.role != RuleRole.inlined || target.recoveryExpr != invalidExpr || target.actionKind != ActionKind.none || target.bodyExpr == invalidExpr)
			break;
		current = target.bodyExpr;
	}
	const sequenceNode = grammar.expressions[current];
	if (sequenceNode.kind != ExprKind.sequence || sequenceNode.second < 2) return FirstGuardResult(noTarget, true);
	const firstItem = grammar.expressions[grammar.children[sequenceNode.first]];
	if (firstItem.kind != ExprKind.ruleRef) return FirstGuardResult(noTarget, true);
	immutable triviaIndex = compiled.rules[firstItem.first].fastTriviaIndex;
	if (triviaIndex == noTarget || triviaIndex >= ushort.max) return FirstGuardResult(noTarget, true);
	immutable secondId = grammar.children[sequenceNode.first + 1];
	immutable leadByte = leadingOneByte(grammar, secondId, 0);
	if (leadByte < 0 || leadByte >= 128) return FirstGuardResult(noTarget, true);
	if (exprFirst(grammar, compiled, secondId, 0).nullable || exprStartsWithSideEffect(grammar, compiled, secondId, 0))
		return FirstGuardResult(noTarget, true);
	const spec = compiled.fastTrivia[triviaIndex];
	if ((spec.wsAsciiBits[leadByte >> 6] & (1UL << (leadByte & 63))) != 0)
		return FirstGuardResult(noTarget, true);
	immutable guardPc = cast(uint) fp.dynarray.size(compiled.code);
	return emitInstruction(compiled, OpCode.guardTriviaByte, 0, cast(ushort) triviaIndex, cast(ubyte) leadByte)
		? FirstGuardResult(guardPc, true) : FirstGuardResult(noTarget, false);
}

private FirstGuardResult emitFirstGuard(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId exprId) @trusted {
	immutable triviaGuard = tryEmitTriviaByteGuard(grammar, compiled, exprId);
	if (!triviaGuard.ok || triviaGuard.guardPc != noTarget) return triviaGuard;
	immutable mask = canGuardFirst(grammar, compiled, exprId);
	if (mask.isNull) return FirstGuardResult(noTarget, true);
	immutable packed = leadingTwoBytes(grammar, exprId, 0);
	if (packed != uint.max) {
		immutable guardPc = cast(uint) fp.dynarray.size(compiled.code);
		return emitInstruction(compiled, OpCode.jumpIfNotTwoBytes, 0, cast(ushort) packed) ? FirstGuardResult(guardPc, true) : FirstGuardResult(noTarget, false);
	}
	immutable oneByte = singleByteFromSet(mask.get);
	if (oneByte >= 0) {
		immutable guardPc = cast(uint) fp.dynarray.size(compiled.code);
		return emitInstruction(compiled, OpCode.jumpIfNotByte, 0, cast(ushort) oneByte) ? FirstGuardResult(guardPc, true) : FirstGuardResult(noTarget, false);
	}
	immutable maskIndex = addFirstMask(compiled, mask.get);
	if (maskIndex == uint.max) return FirstGuardResult(noTarget, false);
	if (maskIndex >= ushort.max) return FirstGuardResult(noTarget, true);
	immutable guardPc = cast(uint) fp.dynarray.size(compiled.code);
	return emitInstruction(compiled, OpCode.jumpIfNotFirst, 0, cast(ushort) maskIndex) ? FirstGuardResult(guardPc, true) : FirstGuardResult(noTarget, false);
}

private int singleByteLiteral(ref const Grammar grammar, ExprId exprId) @trusted {
	const node = grammar.expressions[exprId];
	if (node.kind != ExprKind.literal) return -1;
	const text = fp.string.slice(grammar.literals[node.first]);
	if (text.length != 1) return -1;
	return cast(int)(cast(ubyte) text[0]);
}

private int twoByteLiteral(ref const Grammar grammar, ExprId exprId) @trusted {
	const node = grammar.expressions[exprId];
	if (node.kind != ExprKind.literal) return -1;
	const text = fp.string.slice(grammar.literals[node.first]);
	if (text.length != 2) return -1;
	return cast(int)(cast(uint)(cast(ubyte) text[0]) | (cast(uint)(cast(ubyte) text[1]) << 8));
}

private enum EmitOutcome : ubyte {
	none,
	emitted,
	failed,
}

private EmitOutcome tryEmitSimpleArmOrJump(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, bool insideToken, ref fp.dynarray.DynamicArray!uint commitJumps) @trusted {
	immutable singleByte = singleByteLiteral(grammar, childId);
	if (singleByte >= 0) {
		immutable matchPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitInstruction(compiled, OpCode.matchByteOrJump, 0, cast(ushort) singleByte)) return EmitOutcome.failed;
		if (!fp.dynarray.pushBack(commitJumps, cast(uint) fp.dynarray.size(compiled.code))) return EmitOutcome.failed;
		if (!emitInstruction(compiled, OpCode.jump, 0)) return EmitOutcome.failed;
		compiled.code[matchPc].operand = cast(uint) fp.dynarray.size(compiled.code);
		return EmitOutcome.emitted;
	}
	immutable twoBytes = twoByteLiteral(grammar, childId);
	if (twoBytes >= 0) {
		immutable matchPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitInstruction(compiled, OpCode.matchTwoBytesOrJump, 0, cast(ushort) twoBytes)) return EmitOutcome.failed;
		if (!fp.dynarray.pushBack(commitJumps, cast(uint) fp.dynarray.size(compiled.code))) return EmitOutcome.failed;
		if (!emitInstruction(compiled, OpCode.jump, 0)) return EmitOutcome.failed;
		compiled.code[matchPc].operand = cast(uint) fp.dynarray.size(compiled.code);
		return EmitOutcome.emitted;
	}
	immutable directClass = resolveDirectCharClass(grammar, compiled, childId, insideToken, 0);
	if (directClass < ushort.max) {
		immutable matchPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitInstruction(compiled, OpCode.matchCharClassOrJump, 0, cast(ushort) directClass)) return EmitOutcome.failed;
		if (!fp.dynarray.pushBack(commitJumps, cast(uint) fp.dynarray.size(compiled.code))) return EmitOutcome.failed;
		if (!emitInstruction(compiled, OpCode.jump, 0)) return EmitOutcome.failed;
		compiled.code[matchPc].operand = cast(uint) fp.dynarray.size(compiled.code);
		return EmitOutcome.emitted;
	}
	return EmitOutcome.none;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitOrderedChoiceAlts(ref const Grammar grammar, ref CompiledGrammar compiled, const(ExprId)[] alts, size_t depth, bool insideToken, bool inChoice, uint leadingPlusClass = uint.max, LabelId committedLabel = invalidLabel) @trusted {
	fp.dynarray.DynamicArray!uint commitJumps;
	scope(exit) fp.dynarray.free(commitJumps);
	foreach (i, childId; alts) {
		immutable useLeadingPlus = i == 0 && leadingPlusClass != uint.max;
		if (i + 1 < alts.length) {
			if (!useLeadingPlus) {
				immutable armOutcome = tryEmitSimpleArmOrJump(grammar, compiled, childId, insideToken, commitJumps);
				if (armOutcome == EmitOutcome.failed) return false;
				if (armOutcome == EmitOutcome.emitted) continue;
			}
			immutable guard = emitFirstGuard(grammar, compiled, childId);
			if (!guard.ok) return false;
			immutable choicePc = cast(uint) fp.dynarray.size(compiled.code);
			if (!emitInstruction(compiled, OpCode.choice, 0)) return false;
			if (useLeadingPlus) {
				if (!emitInstruction(compiled, OpCode.matchCharClassPlus, leadingPlusClass)) return false;
			} else if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, true, invalidLabel)) {
				return false;
			}
			if (!fp.dynarray.pushBack(commitJumps, cast(uint) fp.dynarray.size(compiled.code))) return false;
			if (!emitInstruction(compiled, OpCode.commit, 0)) return false;
			immutable nextArmPc = cast(uint) fp.dynarray.size(compiled.code);
			compiled.code[choicePc].operand = nextArmPc;
			if (guard.guardPc != noTarget) compiled.code[guard.guardPc].operand = nextArmPc;
		} else {
			if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, inChoice, committedLabel)) return false;
		}
	}
	immutable endPc = cast(uint) fp.dynarray.size(compiled.code);
	foreach (i; 0 .. fp.dynarray.size(commitJumps))
		compiled.code[commitJumps[i]].operand = endPc;
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitOrderedChoice(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node, size_t depth, bool insideToken, bool inChoice, uint leadingPlusClass = uint.max, LabelId committedLabel = invalidLabel) @trusted {
	fp.dynarray.DynamicArray!ExprId alts;
	scope(exit) fp.dynarray.free(alts);
	foreach (i; 0 .. node.second) {
		if (!collectFlattenedChoiceAlts(grammar, grammar.children[node.first + i], insideToken, alts, 0))
			return false;
	}
	return emitOrderedChoiceAlts(grammar, compiled, fp.dynarray.slice(alts), depth, insideToken, inChoice, leadingPlusClass, committedLabel);
}

private uint internCompiledLiteral(ref CompiledGrammar compiled, const(char)[] text) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.literals))
		if (fp.string.equal(compiled.literals[i], text)) return cast(uint) i;
	fp.string.String copied;
	if (!cloneStringField(copied, text)) return uint.max;
	if (!fp.dynarray.pushBack(compiled.literals, copied)) return uint.max;
	return cast(uint)(fp.dynarray.size(compiled.literals) - 1);
}

private uint buildDefaultWordBoundaryClass(ref CompiledGrammar compiled) @trusted {
	static immutable uint[2][4] ranges = [['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	immutable startIdx = cast(uint) fp.dynarray.size(compiled.charRanges);
	foreach (range; ranges) {
		if (!fp.dynarray.pushBack(compiled.charRanges, range)) {
			cast(void) fp.dynarray.resize(compiled.charRanges, startIdx);
			return uint.max;
		}
	}
	immutable classIdx = cast(uint) fp.dynarray.size(compiled.charClasses);
	if (!fp.dynarray.pushBack(compiled.charClasses, makeCharClassSpan(ranges[], startIdx, NegationMode.positive))) {
		cast(void) fp.dynarray.resize(compiled.charRanges, startIdx);
		return uint.max;
	}
	return classIdx;
}

private KeywordBuildResult buildReservedKeywordSpec(ref const Grammar grammar, ref CompiledGrammar compiled, bool allowNoBoundary) @trusted {
	immutable kwCount = fp.dynarray.size(grammar.reservedKeywords);
	if (kwCount == 0) return KeywordBuildResult.init;

	uint boundaryClass = noTarget;
	if (grammar.wordContinueRule != invalidRule) {
		boundaryClass = resolveDirectCharClass(grammar, compiled, grammar.rules[grammar.wordContinueRule].bodyExpr, true, 0);
		if (boundaryClass == uint.max) {
			if (!allowNoBoundary) return KeywordBuildResult.init;
			boundaryClass = noTarget;
		}
	} else {
		boundaryClass = buildDefaultWordBoundaryClass(compiled);
		if (boundaryClass == uint.max) return KeywordBuildResult(noTarget, EmitOutcome.failed);
	}

	fp.dynarray.DynamicArray!uint litIndices;
	scope(exit) fp.dynarray.free(litIndices);
	foreach (i; 0 .. kwCount) {
		const word = fp.string.slice(grammar.reservedKeywords[i]);
		if (word.length == 0) continue;
		if (!allowNoBoundary && cast(ubyte) word[0] >= 128) return KeywordBuildResult.init;
		immutable litIdx = internCompiledLiteral(compiled, word);
		if (litIdx == uint.max) return KeywordBuildResult(noTarget, EmitOutcome.failed);
		if (!fp.dynarray.pushBack(litIndices, litIdx)) return KeywordBuildResult(noTarget, EmitOutcome.failed);
	}
	immutable count = fp.dynarray.size(litIndices);
	if (count == 0) return KeywordBuildResult.init;
	// Sort longest-first so longer keywords never get shadowed by shorter prefixes.
	foreach (i; 1 .. count) {
		immutable cand = litIndices[i];
		immutable candLen = fp.string.size(compiled.literals[cand]);
		size_t pos = i;
		while (pos > 0 && fp.string.size(compiled.literals[litIndices[pos - 1]]) < candLen) {
			litIndices[pos] = litIndices[pos - 1];
			--pos;
		}
		litIndices[pos] = cand;
	}
	KeywordSetSpec spec;
	spec.literalStart = cast(uint) fp.dynarray.size(compiled.keywordLiterals);
	spec.literalCount = cast(uint) count;
	spec.boundaryClass = boundaryClass;
	foreach (i; 0 .. count) {
		immutable firstByte = cast(ubyte) fp.string.slice(compiled.literals[litIndices[i]])[0];
		if (firstByte < 128) spec.firstAsciiBits[firstByte >> 6] |= 1UL << (firstByte & 63);
		if (!fp.dynarray.pushBack(compiled.keywordLiterals, litIndices[i]))
			return KeywordBuildResult(noTarget, EmitOutcome.failed);
	}
	immutable specIndex = cast(uint) fp.dynarray.size(compiled.keywordSets);
	if (!fp.dynarray.pushBack(compiled.keywordSets, spec))
		return KeywordBuildResult(noTarget, EmitOutcome.failed);
	return KeywordBuildResult(specIndex, EmitOutcome.emitted);
}

private bool emitAtomExpr(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node) @trusted {
	switch (node.kind) {
		case ExprKind.empty:
			return true;
		case ExprKind.anyChar:
			return emitInstruction(compiled, OpCode.matchAny);
		case ExprKind.literal:
			const literalSlice = fp.string.slice(compiled.literals[node.first]);
			if (literalSlice.length == 1)
				return emitInstruction(compiled, OpCode.matchByte, node.first, cast(ushort)(cast(ubyte) literalSlice[0]));
			if (literalSlice.length == 2) {
				immutable packed = cast(ushort)(cast(uint)(cast(ubyte) literalSlice[0]) | (cast(uint)(cast(ubyte) literalSlice[1]) << 8));
				return emitInstruction(compiled, OpCode.matchTwoBytes, node.first, packed);
			}
			return emitInstruction(compiled, OpCode.matchLiteral, node.first);
		case ExprKind.charClass:
			return emitInstruction(compiled, OpCode.matchCharClass, node.first);
		case ExprKind.ruleRef:
			return emitInstruction(compiled, OpCode.call, node.first);
		case ExprKind.cut:
			return emitInstruction(compiled, OpCode.cut, node.first);
		case ExprKind.labeledFail:
			return emitInstruction(compiled, OpCode.throwLabel, node.first);
		case ExprKind.pratt:
			return emitInstruction(compiled, OpCode.pratt, node.first);
		case ExprKind.lexicalHook:
			return emitInstruction(compiled, OpCode.lexicalHook, node.first);
		case ExprKind.never:
			return emitInstruction(compiled, OpCode.failNever);
		case ExprKind.backref:
			return emitInstruction(compiled, OpCode.matchBackref, node.first, 0, cast(ubyte) node.second);
		case ExprKind.layoutOp:
			return emitInstruction(compiled, OpCode.layoutOp, node.second, cast(ushort) node.first);
		case ExprKind.failMessage:
			immutable compactLabel = node.second == invalidLabel ? ushort.max : cast(ushort) node.second;
			return emitInstruction(compiled, OpCode.failMessage, node.first, compactLabel);
		case ExprKind.namedHook:
			immutable resolved = findHookByName(grammar, fp.string.slice(grammar.hookNames[node.first]));
			return resolved != noHook && emitInstruction(compiled, OpCode.lexicalHook, resolved);
		default:
			return false;
	}
}

private EmitOutcome tryEmitOptionalTriviaByteCut(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	if (inChoice || insideToken) return EmitOutcome.none;
	ExprId current = childId;
	foreach (_; 0 .. 6) {
		const node = grammar.expressions[current];
		if (node.kind != ExprKind.ruleRef) break;
		const target = &grammar.rules[node.first];
		if (target.role != RuleRole.inlined || target.recoveryExpr != invalidExpr || target.actionKind != ActionKind.none || target.bodyExpr == invalidExpr)
			break;
		current = target.bodyExpr;
	}
	const sequenceNode = grammar.expressions[current];
	if (sequenceNode.kind != ExprKind.sequence || sequenceNode.second < 3) return EmitOutcome.none;
	const item0 = grammar.expressions[grammar.children[sequenceNode.first]];
	if (item0.kind != ExprKind.ruleRef) return EmitOutcome.none;
	immutable triviaIndex = compiled.rules[item0.first].fastTriviaIndex;
	if (triviaIndex == noTarget || triviaIndex >= ushort.max) return EmitOutcome.none;
	immutable item1Id = grammar.children[sequenceNode.first + 1];
	immutable leadByte = singleByteLiteral(grammar, item1Id);
	if (leadByte < 0 || leadByte >= 128) return EmitOutcome.none;
	const spec = compiled.fastTrivia[triviaIndex];
	if ((spec.wsAsciiBits[leadByte >> 6] & (1UL << (leadByte & 63))) != 0) return EmitOutcome.none;
	const item2 = grammar.expressions[grammar.children[sequenceNode.first + 2]];
	bool hasImmediateCut = item2.kind == ExprKind.cut;
	if (!hasImmediateCut && item2.kind == ExprKind.ruleRef && compiled.rules[item2.first].fastTriviaIndex != noTarget && sequenceNode.second >= 4)
		hasImmediateCut = grammar.expressions[grammar.children[sequenceNode.first + 3]].kind == ExprKind.cut;
	if (!hasImmediateCut) return EmitOutcome.none;

	immutable matchPc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.matchTriviaByteOrJump, 0, cast(ushort) triviaIndex, cast(ubyte) leadByte)) return EmitOutcome.failed;
	immutable jumpSlowPc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.jump, 0)) return EmitOutcome.failed;
	immutable fastPc = cast(uint) fp.dynarray.size(compiled.code);
	const tailNode = ExprNode(sequenceNode.first + 2, sequenceNode.second - 2, 0, ExprKind.sequence);
	if (!emitSequenceExpr(grammar, compiled, tailNode, depth + 1, insideToken, false, committedLabel)) return EmitOutcome.failed;
	immutable doneJumpPc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.jump, 0)) return EmitOutcome.failed;
	immutable slowPc = cast(uint) fp.dynarray.size(compiled.code);
	immutable slowChoicePc = slowPc;
	if (!emitInstruction(compiled, OpCode.choice, 0)) return EmitOutcome.failed;
	if (!emitExpr(grammar, compiled, grammar.children[sequenceNode.first], depth + 1, insideToken, true, invalidLabel)) return EmitOutcome.failed;
	if (!emitExpr(grammar, compiled, item1Id, depth + 1, insideToken, true, invalidLabel)) return EmitOutcome.failed;
	if (!emitInstruction(compiled, OpCode.commit, fastPc)) return EmitOutcome.failed;
	immutable optEnd = cast(uint) fp.dynarray.size(compiled.code);
	compiled.code[matchPc].operand = optEnd;
	compiled.code[jumpSlowPc].operand = slowPc;
	compiled.code[doneJumpPc].operand = optEnd;
	compiled.code[slowChoicePc].operand = optEnd;
	return EmitOutcome.emitted;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitOptionalExpr(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	immutable singleByte = singleByteLiteral(grammar, childId);
	if (singleByte >= 0) {
		immutable nextPc = cast(uint) fp.dynarray.size(compiled.code) + 1;
		return emitInstruction(compiled, OpCode.matchByteOrJump, nextPc, cast(ushort) singleByte);
	}
	immutable twoBytes = twoByteLiteral(grammar, childId);
	if (twoBytes >= 0) {
		immutable nextPc = cast(uint) fp.dynarray.size(compiled.code) + 1;
		return emitInstruction(compiled, OpCode.matchTwoBytesOrJump, nextPc, cast(ushort) twoBytes);
	}
	immutable directClass = resolveDirectCharClass(grammar, compiled, childId, insideToken, 0);
	if (directClass < ushort.max) {
		immutable nextPc = cast(uint) fp.dynarray.size(compiled.code) + 1;
		return emitInstruction(compiled, OpCode.matchCharClassOrJump, nextPc, cast(ushort) directClass);
	}
	immutable fused = tryEmitOptionalTriviaByteCut(grammar, compiled, childId, depth, insideToken, inChoice, committedLabel);
	if (fused == EmitOutcome.failed) return false;
	if (fused == EmitOutcome.emitted) return true;
	immutable guard = emitFirstGuard(grammar, compiled, childId);
	if (!guard.ok) return false;
	immutable optChoice = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.choice, 0)) return false;
	if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, true, invalidLabel)) return false;
	immutable optCommit = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.commit, 0)) return false;
	immutable optEnd = cast(uint) fp.dynarray.size(compiled.code);
	compiled.code[optChoice].operand = optEnd;
	compiled.code[optCommit].operand = optEnd;
	if (guard.guardPc != noTarget) compiled.code[guard.guardPc].operand = optEnd;
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool exprHasNestedRule(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return true;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case ExprKind.empty:
		case ExprKind.anyChar:
		case ExprKind.literal:
		case ExprKind.charClass:
		case ExprKind.cut:
		case ExprKind.labeledFail:
		case ExprKind.lexicalHook:
		case ExprKind.never:
		case ExprKind.backref:
		case ExprKind.layoutOp:
		case ExprKind.failMessage:
		case ExprKind.namedHook:
		case ExprKind.reservedWord:
			return false;
		case ExprKind.ruleRef:
			const target = &grammar.rules[node.first];
			if (target.role == RuleRole.inlined && target.recoveryExpr == invalidExpr && fp.string.size(target.hookName) == 0)
				return exprHasNestedRule(grammar, target.bodyExpr, depth + 1);
			return true;
		case ExprKind.pratt:
		case ExprKind.field:
			return true;
		case ExprKind.optional:
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.capture:
		case ExprKind.contextScope:
			return exprHasNestedRule(grammar, node.first, depth + 1);
		case ExprKind.recover:
			return exprHasNestedRule(grammar, node.first, depth + 1) || exprHasNestedRule(grammar, node.third, depth + 1);
		case ExprKind.sequence:
		case ExprKind.choice:
			foreach (i; 0 .. node.second)
				if (exprHasNestedRule(grammar, grammar.children[node.first + i], depth + 1)) return true;
			return false;
	}
}

// bounded: depth is capped at 8 inline-rule hops
private uint resolveDirectCharClass(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId exprId, bool insideToken, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= 8) return uint.max;
	const node = grammar.expressions[exprId];
	if (node.kind == ExprKind.charClass) return node.first;
	if (node.kind == ExprKind.ruleRef) {
		const target = &grammar.rules[node.first];
		if ((target.role == RuleRole.inlined || insideToken) && target.recoveryExpr == invalidExpr)
			return resolveDirectCharClass(grammar, compiled, target.bodyExpr, insideToken, depth + 1);
	}
	if (node.kind == ExprKind.sequence && node.second == 2) {
		const first = grammar.expressions[grammar.children[node.first]];
		const second = grammar.expressions[grammar.children[node.first + 1]];
		if (first.kind == ExprKind.notPredicate && second.kind == ExprKind.anyChar) {
			immutable stopClass = resolveDirectCharClass(grammar, compiled, first.first, insideToken, depth + 1);
			if (stopClass != uint.max && compiled.charClasses[stopClass].negation == NegationMode.positive && !charClassMatchesNonAscii(compiled, stopClass)) {
				const stopSpan = compiled.charClasses[stopClass];
				CharClassSpan negated = stopSpan;
				negated.asciiBits = [~stopSpan.asciiBits[0], ~stopSpan.asciiBits[1]];
				negated.negation = NegationMode.negated;
				immutable negIndex = cast(uint) fp.dynarray.size(compiled.charClasses);
				if (!fp.dynarray.pushBack(compiled.charClasses, negated)) return uint.max;
				return negIndex;
			}
		}
	}
	if (node.kind == ExprKind.choice)
		return tryBuildMergedCharClass(grammar, compiled, node, insideToken, depth);
	return uint.max;
}

private enum InlineCheck : ubyte {
	inlineable,
	callOnly,
	cyclic,
}

private InlineCheck checkRuleRefInline(ref const Grammar grammar, RuleId ruleId, ref RuleId[6] activeRules, size_t activeDepth, ref size_t remainingNodes, bool allowNestedCalls, LabelId allowCutLabel) @trusted {
	const target = &grammar.rules[ruleId];
	if (allowNestedCalls && target.role != RuleRole.inlined) return InlineCheck.inlineable;
	if (activeRules[0] == ruleId) return InlineCheck.cyclic;
	foreach (i; 1 .. activeDepth)
		if (activeRules[i] == ruleId) return allowNestedCalls ? InlineCheck.callOnly : InlineCheck.cyclic;
	if (activeDepth >= activeRules.length || target.recoveryExpr != invalidExpr || target.actionKind != ActionKind.none || target.bodyExpr == invalidExpr)
		return allowNestedCalls ? InlineCheck.inlineable : InlineCheck.callOnly;
	immutable savedBudget = remainingNodes;
	activeRules[activeDepth] = ruleId;
	immutable nested = exprCanInlineRule(grammar, target.bodyExpr, activeRules, activeDepth + 1, remainingNodes, allowNestedCalls, allowCutLabel);
	if (nested == InlineCheck.cyclic) return InlineCheck.cyclic;
	if (nested == InlineCheck.callOnly && allowNestedCalls) {
		remainingNodes = savedBudget;
		return InlineCheck.inlineable;
	}
	return nested;
}

// bounded: depth is capped at 6 inline-rule hops and total node budget at 96
private InlineCheck exprCanInlineRule(ref const Grammar grammar, ExprId exprId, ref RuleId[6] activeRules, size_t activeDepth, ref size_t remainingNodes, bool allowNestedCalls, LabelId allowCutLabel) @trusted {
	if (exprId == invalidExpr || remainingNodes == 0) return InlineCheck.callOnly;
	--remainingNodes;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case ExprKind.empty:
		case ExprKind.anyChar:
		case ExprKind.literal:
		case ExprKind.charClass:
		case ExprKind.lexicalHook:
		case ExprKind.never:
		case ExprKind.backref:
		case ExprKind.layoutOp:
		case ExprKind.reservedWord:
			return InlineCheck.inlineable;
		case ExprKind.cut:
			return (allowCutLabel != invalidLabel && node.first == allowCutLabel) ? InlineCheck.inlineable : InlineCheck.callOnly;
		case ExprKind.labeledFail:
		case ExprKind.failMessage:
		case ExprKind.pratt:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
		case ExprKind.namedHook:
			return InlineCheck.callOnly;
		case ExprKind.recover:
			if (!allowNestedCalls) return InlineCheck.callOnly;
			immutable firstCheck = exprCanInlineRule(grammar, node.first, activeRules, activeDepth, remainingNodes, allowNestedCalls, invalidLabel);
			if (firstCheck != InlineCheck.inlineable) return firstCheck;
			return exprCanInlineRule(grammar, node.third, activeRules, activeDepth, remainingNodes, allowNestedCalls, invalidLabel);
		case ExprKind.ruleRef:
			return checkRuleRefInline(grammar, node.first, activeRules, activeDepth, remainingNodes, allowNestedCalls, allowCutLabel);
		case ExprKind.optional:
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
			return exprCanInlineRule(grammar, node.first, activeRules, activeDepth, remainingNodes, allowNestedCalls, allowCutLabel);
		case ExprKind.sequence:
		case ExprKind.choice:
			foreach (i; 0 .. node.second) {
				immutable childCheck = exprCanInlineRule(grammar, grammar.children[node.first + i], activeRules, activeDepth, remainingNodes, allowNestedCalls, allowCutLabel);
				if (childCheck != InlineCheck.inlineable) return childCheck;
			}
			return InlineCheck.inlineable;
	}
}

private bool canBytecodeInlineRule(ref const Grammar grammar, RuleId ruleId, bool insideToken, LabelId allowCutLabel = invalidLabel) @trusted {
	const target = &grammar.rules[ruleId];
	if (target.recoveryExpr != invalidExpr || target.bodyExpr == invalidExpr || target.actionKind != ActionKind.none)
		return false;
	if (fp.string.size(target.expectLabel) > 0 || fp.string.size(target.hookName) > 0 || target.layoutScope != LayoutScopeKind.none || target.flagScopeMode != FlagScopeMode.none)
		return false;
	if (target.role == RuleRole.inlined) {
		RuleId[6] activeRules = invalidRule;
		activeRules[0] = ruleId;
		size_t budget = 256;
		return exprCanInlineRule(grammar, target.bodyExpr, activeRules, 1, budget, true, allowCutLabel) == InlineCheck.inlineable;
	}
	if (insideToken) {
		RuleId[6] activeRules = invalidRule;
		activeRules[0] = ruleId;
		size_t budget = 48;
		return exprCanInlineRule(grammar, target.bodyExpr, activeRules, 1, budget, false, invalidLabel) == InlineCheck.inlineable;
	}
	return false;
}

private EmitOutcome tryEmitFusedWithTrivia(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId firstId, uint triviaIndex, bool insideToken) @trusted {
	if (insideToken) return EmitOutcome.none;
	immutable singleByte = singleByteLiteral(grammar, firstId);
	if (singleByte >= 0 && singleByte < 128) {
		immutable litIndex = grammar.expressions[firstId].first;
		if (!emitInstruction(compiled, OpCode.matchByteTrivia, litIndex, cast(ushort) singleByte)) return EmitOutcome.failed;
		return emitInstruction(compiled, OpCode.skipTriviaFast, triviaIndex) ? EmitOutcome.emitted : EmitOutcome.failed;
	}
	const firstNode = grammar.expressions[firstId];
	if (firstNode.kind != ExprKind.ruleRef) return EmitOutcome.none;
	const ruleMeta = &compiled.rules[firstNode.first];
	if (ruleMeta.tokenPairIndex != noTarget) {
		if (!emitInstruction(compiled, OpCode.matchTokenPairTrivia, ruleMeta.tokenPairIndex)) return EmitOutcome.failed;
		return emitInstruction(compiled, OpCode.skipTriviaFast, triviaIndex) ? EmitOutcome.emitted : EmitOutcome.failed;
	}
	if (ruleMeta.isSimpleToken && ruleMeta.fastFirstByte != 0 && firstNode.first < ushort.max) {
		if (!emitInstruction(compiled, OpCode.callTokenTrivia, firstNode.first, cast(ushort) firstNode.first, ruleMeta.fastFirstByte)) return EmitOutcome.failed;
		return emitInstruction(compiled, OpCode.skipTriviaFast, triviaIndex) ? EmitOutcome.emitted : EmitOutcome.failed;
	}
	return EmitOutcome.none;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitSequenceExpr(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	LabelId activeCommit = inChoice ? invalidLabel : committedLabel;
	size_t i = 0;
	while (i < node.second) {
		immutable firstId = grammar.children[node.first + i];
		if (i + 1 < node.second) {
			immutable secondId = grammar.children[node.first + i + 1];
			const secondNode = grammar.expressions[secondId];
			if (secondNode.kind == ExprKind.zeroOrMore) {
				immutable firstClass = resolveDirectCharClass(grammar, compiled, firstId, insideToken, 0);
				if (firstClass < ushort.max) {
					immutable starClass = resolveDirectCharClass(grammar, compiled, secondNode.first, insideToken, 0);
					if (starClass != uint.max) {
						if (!emitInstruction(compiled, OpCode.matchCharClassPair, starClass, cast(ushort) firstClass))
							return false;
						i += 2;
						continue;
					}
				}
			} else if (secondNode.kind == ExprKind.ruleRef && compiled.rules[secondNode.first].fastTriviaIndex != noTarget) {
				immutable fused = tryEmitFusedWithTrivia(grammar, compiled, firstId, compiled.rules[secondNode.first].fastTriviaIndex, insideToken);
				if (fused == EmitOutcome.failed) return false;
				if (fused == EmitOutcome.emitted) {
					i += 2;
					continue;
				}
			}
		}
		if (!emitExpr(grammar, compiled, firstId, depth + 1, insideToken, inChoice, activeCommit)) return false;
		const firstNode = grammar.expressions[firstId];
		if (!inChoice && firstNode.kind == ExprKind.cut && firstNode.first != invalidLabel)
			activeCommit = firstNode.first;
		++i;
	}
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitChoiceExpr(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	immutable mergedClass = tryBuildMergedCharClass(grammar, compiled, node, insideToken, 0);
	if (mergedClass != uint.max)
		return emitInstruction(compiled, OpCode.matchCharClass, mergedClass);
	fp.dynarray.DynamicArray!ExprId alts;
	scope(exit) fp.dynarray.free(alts);
	foreach (i; 0 .. node.second) {
		if (!collectFlattenedChoiceAlts(grammar, grammar.children[node.first + i], insideToken, alts, 0))
			return false;
	}
	const flatAlts = fp.dynarray.slice(alts);
	if (canUsePredictAlts(grammar, compiled, flatAlts))
		return emitPredictiveChoiceAlts(grammar, compiled, flatAlts, depth, insideToken, inChoice, committedLabel);
	immutable partialPlan = planPartialPredictAlts(grammar, compiled, flatAlts);
	if (partialPlan.valid)
		return emitPartialPredictAlts(grammar, compiled, flatAlts, partialPlan, depth, insideToken, inChoice, committedLabel);
	return emitOrderedChoiceAlts(grammar, compiled, flatAlts, depth, insideToken, inChoice, uint.max, committedLabel);
}

private bool emitRuleRefExpr(ref const Grammar grammar, ref CompiledGrammar compiled, RuleId ruleId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel) @trusted {
	const ruleMeta = &compiled.rules[ruleId];
	if (ruleMeta.fastTriviaIndex != noTarget)
		return emitInstruction(compiled, OpCode.skipTriviaFast, ruleMeta.fastTriviaIndex);
	if (canBytecodeInlineRule(grammar, ruleId, insideToken, inChoice ? invalidLabel : committedLabel))
		return emitExpr(grammar, compiled, grammar.rules[ruleId].bodyExpr, depth + 1, insideToken, inChoice, committedLabel);
	if (!insideToken && ruleMeta.singleByteTokenLit != noTarget && ruleId < ushort.max) {
		immutable byteVal = cast(ubyte) fp.string.slice(compiled.literals[ruleMeta.singleByteTokenLit])[0];
		return emitInstruction(compiled, OpCode.matchByteToken, ruleMeta.singleByteTokenLit, cast(ushort) ruleId, byteVal);
	}
	if (!insideToken && ruleMeta.tokenPairIndex != noTarget)
		return emitInstruction(compiled, OpCode.matchTokenPair, ruleMeta.tokenPairIndex);
	if (!insideToken && ruleMeta.isSimpleToken && ruleId < ushort.max)
		return emitInstruction(compiled, OpCode.callToken, ruleId, cast(ushort) ruleId, ruleMeta.fastFirstByte);
	return emitInstruction(compiled, OpCode.call, ruleId);
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitContextOrAtomExpr(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel) @trusted {
	switch (node.kind) {
		case ExprKind.capture:
			if (!emitInstruction(compiled, OpCode.captureBegin, node.second)) return false;
			if (!emitExpr(grammar, compiled, node.first, depth + 1, insideToken, inChoice, committedLabel)) return false;
			return emitInstruction(compiled, OpCode.captureEnd, node.second);
		case ExprKind.contextScope:
			if (!emitInstruction(compiled, OpCode.scopeEnter)) return false;
			if (!emitExpr(grammar, compiled, node.first, depth + 1, insideToken, inChoice, committedLabel)) return false;
			return emitInstruction(compiled, OpCode.scopeExit);
		case ExprKind.field:
			if (!emitInstruction(compiled, OpCode.fieldBegin, node.second)) return false;
			if (!emitExpr(grammar, compiled, node.first, depth + 1, insideToken, inChoice, committedLabel)) return false;
			return emitInstruction(compiled, OpCode.fieldEnd, node.second);
		case ExprKind.reservedWord:
			return emitReservedWordExpr(grammar, compiled, depth, insideToken);
		default:
			return emitAtomExpr(grammar, compiled, node);
	}
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitExpr(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId exprId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel = invalidLabel) @trusted {
	if (depth >= maxExpressionDepth) return false;
	const node = grammar.expressions[exprId];
	switch (node.kind) {
		case ExprKind.ruleRef:
			return emitRuleRefExpr(grammar, compiled, node.first, depth, insideToken, inChoice, committedLabel);
		case ExprKind.token:
			// An enclosing token already covers this text, and its leaf replaces any emitted inside it.
			if (insideToken) return emitExpr(grammar, compiled, node.first, depth + 1, true, inChoice, committedLabel);
			const inner = grammar.expressions[node.first];
			if (inner.kind == ExprKind.literal)
				return emitInstruction(compiled, OpCode.matchLiteralToken, inner.first, cast(ushort) node.second);
			if (!emitInstruction(compiled, OpCode.openToken, node.second)) return false;
			if (!emitExpr(grammar, compiled, node.first, depth + 1, true, inChoice, committedLabel)) return false;
			return emitInstruction(compiled, OpCode.closeToken);
		case ExprKind.sequence:
			return emitSequenceExpr(grammar, compiled, node, depth, insideToken, inChoice, committedLabel);
		case ExprKind.choice:
			return emitChoiceExpr(grammar, compiled, node, depth, insideToken, inChoice, committedLabel);
		case ExprKind.zeroOrMore:
			return emitZeroOrMore(grammar, compiled, node.first, depth, insideToken, inChoice, committedLabel);
		case ExprKind.oneOrMore:
			immutable plusClass = resolveDirectCharClass(grammar, compiled, node.first, insideToken, 0);
			if (plusClass != uint.max)
				return emitInstruction(compiled, OpCode.matchCharClassPlus, plusClass);
			if (!emitExpr(grammar, compiled, node.first, depth + 1, insideToken, inChoice, committedLabel)) return false;
			return emitZeroOrMore(grammar, compiled, node.first, depth, insideToken, inChoice, committedLabel);
		case ExprKind.optional:
			return emitOptionalExpr(grammar, compiled, node.first, depth, insideToken, inChoice, committedLabel);
		case ExprKind.andPredicate:
			return emitLookahead(grammar, compiled, node.first, depth, true, insideToken);
		case ExprKind.notPredicate:
			return emitLookahead(grammar, compiled, node.first, depth, false, insideToken);
		case ExprKind.recover:
			return emitRecoverExpr(grammar, compiled, node, depth, insideToken, inChoice);
		case ExprKind.cut:
			if (!inChoice && committedLabel != invalidLabel && node.first == committedLabel)
				return true;
			return emitInstruction(compiled, OpCode.cut, node.first);
		default:
			return emitContextOrAtomExpr(grammar, compiled, node, depth, insideToken, inChoice, committedLabel);
	}
}

private bool emitReservedWordExpr(ref const Grammar grammar, ref CompiledGrammar compiled, size_t depth, bool insideToken) @trusted {
	immutable built = buildReservedKeywordSpec(grammar, compiled, true);
	if (built.outcome == EmitOutcome.failed) return false;
	if (built.outcome != EmitOutcome.emitted)
		return emitInstruction(compiled, OpCode.failNever);
	if (!emitInstruction(compiled, OpCode.matchKeywordSet, built.specIndex)) return false;
	if (compiled.keywordSets[built.specIndex].boundaryClass == noTarget && grammar.wordContinueRule != invalidRule)
		return emitLookahead(grammar, compiled, grammar.rules[grammar.wordContinueRule].bodyExpr, depth + 1, false, insideToken);
	return true;
}

private EmitOutcome tryEmitScanUntilBackref(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode first, const ExprNode second) @trusted {
	const stopNode = grammar.expressions[first.first];
	if (second.kind == ExprKind.anyChar && stopNode.kind == ExprKind.backref) {
		immutable flags = stopNode.second == BackrefMode.caseInsensitive ? cast(ubyte) 2 : cast(ubyte) 0;
		return emitInstruction(compiled, OpCode.scanUntilBackref, stopNode.first, 0, flags) ? EmitOutcome.emitted : EmitOutcome.failed;
	}
	// Peephole-fuse exact-run raw-string loop `(!($q !'c') ('c'+ / .))*` into single `scanUntilBackref`.
	if (stopNode.kind != ExprKind.sequence || stopNode.second != 2) return EmitOutcome.none;
	if (second.kind != ExprKind.choice || second.second != 2) return EmitOutcome.none;
	const stopBackref = grammar.expressions[grammar.children[stopNode.first]];
	const stopGuard = grammar.expressions[grammar.children[stopNode.first + 1]];
	if (stopBackref.kind != ExprKind.backref || stopGuard.kind != ExprKind.notPredicate) return EmitOutcome.none;
	immutable guardByte = singleByteLiteral(grammar, stopGuard.first);
	if (guardByte < 0 || guardByte >= 128) return EmitOutcome.none;
	const bodyFirst = grammar.expressions[grammar.children[second.first]];
	const bodySecond = grammar.expressions[grammar.children[second.first + 1]];
	if (bodyFirst.kind != ExprKind.oneOrMore || bodySecond.kind != ExprKind.anyChar) return EmitOutcome.none;
	if (singleByteLiteral(grammar, bodyFirst.first) != guardByte) return EmitOutcome.none;
	immutable flags = cast(ubyte)(1 | (stopBackref.second == BackrefMode.caseInsensitive ? 2 : 0));
	return emitInstruction(compiled, OpCode.scanUntilBackref, stopBackref.first, cast(ushort) guardByte, flags) ? EmitOutcome.emitted : EmitOutcome.failed;
}

private EmitOutcome tryEmitScanUntil(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, bool insideToken) @trusted {
	const sequence = grammar.expressions[childId];
	if (sequence.kind != ExprKind.sequence || sequence.second != 2) return EmitOutcome.none;
	const first = grammar.expressions[grammar.children[sequence.first]];
	const second = grammar.expressions[grammar.children[sequence.first + 1]];
	if (first.kind != ExprKind.notPredicate) return EmitOutcome.none;

	immutable backrefOutcome = tryEmitScanUntilBackref(grammar, compiled, first, second);
	if (backrefOutcome != EmitOutcome.none) return backrefOutcome;
	if (second.kind != ExprKind.anyChar) return EmitOutcome.none;

	const stopId = first.first;
	const stopNode = grammar.expressions[stopId];
	if (stopNode.kind == ExprKind.literal) {
		const text = fp.string.slice(grammar.literals[stopNode.first]);
		if (text.length == 1 && cast(ubyte) text[0] < 128)
			return emitInstruction(compiled, OpCode.scanUntilByte, cast(ubyte) text[0]) ? EmitOutcome.emitted : EmitOutcome.failed;
		if (text.length == 2 && cast(ubyte) text[0] < 128 && cast(ubyte) text[1] < 128) {
			immutable packed = cast(uint)(cast(ubyte) text[0]) | (cast(uint)(cast(ubyte) text[1]) << 8);
			return emitInstruction(compiled, OpCode.scanUntilTwoBytes, packed) ? EmitOutcome.emitted : EmitOutcome.failed;
		}
		return EmitOutcome.none;
	}
	immutable stopClass = resolveDirectCharClass(grammar, compiled, stopId, insideToken, 0);
	if (stopClass != uint.max && compiled.charClasses[stopClass].negation == NegationMode.positive && !charClassMatchesNonAscii(compiled, stopClass)) {
		const stopSpan = compiled.charClasses[stopClass];
		CharClassSpan negated = stopSpan;
		negated.asciiBits = [~stopSpan.asciiBits[0], ~stopSpan.asciiBits[1]];
		negated.negation = NegationMode.negated;
		immutable negIndex = cast(uint) fp.dynarray.size(compiled.charClasses);
		if (!fp.dynarray.pushBack(compiled.charClasses, negated)) return EmitOutcome.failed;
		return emitInstruction(compiled, OpCode.matchCharClassStar, negIndex) ? EmitOutcome.emitted : EmitOutcome.failed;
	}
	return EmitOutcome.none;
}

private EmitOutcome tryEmitCommittedByteLoop(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel) @trusted {
	if (insideToken) return EmitOutcome.none;
	const seqNode = grammar.expressions[childId];
	if (seqNode.kind != ExprKind.sequence || seqNode.second < 2) return EmitOutcome.none;
	immutable leadByte = singleByteLiteral(grammar, grammar.children[seqNode.first]);
	if (leadByte < 0 || leadByte >= 128) return EmitOutcome.none;
	const item1 = grammar.expressions[grammar.children[seqNode.first + 1]];
	bool hasImmediateCut = item1.kind == ExprKind.cut;
	if (!hasImmediateCut && item1.kind == ExprKind.ruleRef && compiled.rules[item1.first].fastTriviaIndex != noTarget && seqNode.second >= 3)
		hasImmediateCut = grammar.expressions[grammar.children[seqNode.first + 2]].kind == ExprKind.cut;
	if (!hasImmediateCut) return EmitOutcome.none;

	immutable loopPc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.matchByteOrJump, 0, cast(ushort) leadByte)) return EmitOutcome.failed;
	const tailNode = ExprNode(seqNode.first + 1, seqNode.second - 1, 0, ExprKind.sequence);
	if (!emitSequenceExpr(grammar, compiled, tailNode, depth + 1, insideToken, inChoice, committedLabel)) return EmitOutcome.failed;
	if (!emitInstruction(compiled, OpCode.jump, loopPc)) return EmitOutcome.failed;
	compiled.code[loopPc].operand = cast(uint) fp.dynarray.size(compiled.code);
	return EmitOutcome.emitted;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitZeroOrMore(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, size_t depth, bool insideToken, bool inChoice, LabelId committedLabel) @trusted {
	immutable starClass = resolveDirectCharClass(grammar, compiled, childId, insideToken, 0);
	if (starClass != uint.max)
		return emitInstruction(compiled, OpCode.matchCharClassStar, starClass);
	immutable scanOutcome = tryEmitScanUntil(grammar, compiled, childId, insideToken);
	if (scanOutcome == EmitOutcome.failed) return false;
	if (scanOutcome == EmitOutcome.emitted) return true;
	immutable byteLoopOutcome = tryEmitCommittedByteLoop(grammar, compiled, childId, depth, insideToken, inChoice, committedLabel);
	if (byteLoopOutcome == EmitOutcome.failed) return false;
	if (byteLoopOutcome == EmitOutcome.emitted) return true;

	immutable guard = emitFirstGuard(grammar, compiled, childId);
	if (!guard.ok) return false;
	immutable choicePc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.choice, 0)) return false;
	immutable loopPc = cast(uint) fp.dynarray.size(compiled.code);
	ExprId unwrappedChild = childId;
	foreach (_; 0 .. 6) {
		const currentNode = grammar.expressions[unwrappedChild];
		if (currentNode.kind != ExprKind.ruleRef) break;
		const target = &grammar.rules[currentNode.first];
		if ((target.role != RuleRole.inlined && !insideToken) || target.recoveryExpr != invalidExpr || target.actionKind != ActionKind.none || target.bodyExpr == invalidExpr)
			break;
		unwrappedChild = target.bodyExpr;
	}
	const childNode = grammar.expressions[unwrappedChild];
	if (childNode.kind == ExprKind.choice && childNode.second >= 2) {
		immutable arm0Class = resolveDirectCharClass(grammar, compiled, grammar.children[childNode.first], insideToken, 0);
		if (arm0Class != uint.max) {
			if (!emitOrderedChoice(grammar, compiled, childNode, depth + 1, insideToken, true, arm0Class)) return false;
		} else if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, true)) {
			return false;
		}
	} else if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, true)) {
		return false;
	}
	uint loopGuardPc = noTarget;
	if (guard.guardPc != noTarget) {
		loopGuardPc = cast(uint) fp.dynarray.size(compiled.code);
		immutable guardIns = compiled.code[guard.guardPc];
		if (!emitInstruction(compiled, guardIns.opcode, 0, guardIns.aux, guardIns.flags)) return false;
	}
	if (!emitInstruction(compiled, OpCode.partialCommit, loopPc)) return false;
	if (loopGuardPc != noTarget) {
		immutable commitPc = cast(uint) fp.dynarray.size(compiled.code);
		compiled.code[loopGuardPc].operand = commitPc;
		if (!emitInstruction(compiled, OpCode.commit, commitPc + 1)) return false;
	}
	immutable afterLoop = cast(uint) fp.dynarray.size(compiled.code);
	compiled.code[choicePc].operand = afterLoop;
	if (guard.guardPc != noTarget) compiled.code[guard.guardPc].operand = afterLoop;
	return true;
}

// bounded: depth is capped at 6 hops
private bool collectAsciiLiteralChoice(ref const Grammar grammar, ExprId exprId, bool insideToken, size_t depth, ref fp.dynarray.DynamicArray!uint litIndices) @trusted {
	if (exprId == invalidExpr || depth >= 6 || fp.dynarray.size(litIndices) >= 64) return false;
	const node = grammar.expressions[unwrapToken(grammar, exprId)];
	if (node.kind == ExprKind.literal) {
		const text = fp.string.slice(grammar.literals[node.first]);
		if (text.length == 0 || cast(ubyte) text[0] >= 128) return false;
		return fp.dynarray.pushBack(litIndices, node.first);
	}
	if (node.kind == ExprKind.ruleRef) {
		const target = &grammar.rules[node.first];
		if ((target.role == RuleRole.inlined || insideToken) && target.recoveryExpr == invalidExpr)
			return collectAsciiLiteralChoice(grammar, target.bodyExpr, insideToken, depth + 1, litIndices);
		return false;
	}
	if (node.kind == ExprKind.choice) {
		foreach (i; 0 .. node.second)
			if (!collectAsciiLiteralChoice(grammar, grammar.children[node.first + i], insideToken, depth + 1, litIndices))
				return false;
		return node.second > 0;
	}
	return false;
}

private struct KeywordBuildResult {
	uint specIndex = noTarget;
	EmitOutcome outcome = EmitOutcome.none;
}

private KeywordBuildResult tryBuildKeywordSet(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, bool insideToken) @trusted {
	ExprId currentExpr = childId;
	foreach (_; 0 .. 6) {
		const node = grammar.expressions[currentExpr];
		if (node.kind != ExprKind.ruleRef) break;
		const target = &grammar.rules[node.first];
		if ((target.role != RuleRole.inlined && !insideToken) || target.recoveryExpr != invalidExpr) break;
		currentExpr = target.bodyExpr;
	}
	ExprId litExpr = currentExpr;
	uint boundaryClass = noTarget;
	const curNode = grammar.expressions[currentExpr];
	if (curNode.kind == ExprKind.reservedWord)
		return buildReservedKeywordSpec(grammar, compiled, false);
	if (curNode.kind == ExprKind.sequence && curNode.second == 2) {
		const secondNode = grammar.expressions[grammar.children[curNode.first + 1]];
		if (secondNode.kind != ExprKind.notPredicate) return KeywordBuildResult.init;
		boundaryClass = resolveDirectCharClass(grammar, compiled, secondNode.first, insideToken, 0);
		if (boundaryClass == uint.max) return KeywordBuildResult.init;
		litExpr = grammar.children[curNode.first];
	}
	fp.dynarray.DynamicArray!uint lits;
	scope(exit) fp.dynarray.free(lits);
	if (!collectAsciiLiteralChoice(grammar, litExpr, insideToken, 0, lits)) return KeywordBuildResult.init;
	immutable count = fp.dynarray.size(lits);
	if (count == 0 || (count == 1 && boundaryClass == noTarget)) return KeywordBuildResult.init;
	if (boundaryClass != noTarget) {
		foreach (i; 0 .. count) {
			const firstLit = fp.string.slice(compiled.literals[lits[i]]);
			foreach (j; i + 1 .. count) {
				const laterLit = fp.string.slice(compiled.literals[lits[j]]);
				if (laterLit.length > firstLit.length && fp.string.startsWith(laterLit, firstLit))
					return KeywordBuildResult.init;
			}
		}
	}
	KeywordSetSpec spec;
	spec.literalStart = cast(uint) fp.dynarray.size(compiled.keywordLiterals);
	spec.literalCount = cast(uint) count;
	spec.boundaryClass = boundaryClass;
	foreach (i; 0 .. count) {
		immutable firstByte = cast(ubyte) fp.string.slice(compiled.literals[lits[i]])[0];
		spec.firstAsciiBits[firstByte >> 6] |= 1UL << (firstByte & 63);
		if (!fp.dynarray.pushBack(compiled.keywordLiterals, lits[i]))
			return KeywordBuildResult(noTarget, EmitOutcome.failed);
	}
	immutable specIndex = cast(uint) fp.dynarray.size(compiled.keywordSets);
	if (!fp.dynarray.pushBack(compiled.keywordSets, spec))
		return KeywordBuildResult(noTarget, EmitOutcome.failed);
	return KeywordBuildResult(specIndex, EmitOutcome.emitted);
}

private EmitOutcome tryEmitNotKeywordSet(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, bool insideToken) @trusted {
	immutable built = tryBuildKeywordSet(grammar, compiled, childId, insideToken);
	if (built.outcome != EmitOutcome.emitted) return built.outcome;
	return emitInstruction(compiled, OpCode.notKeywordSet, built.specIndex) ? EmitOutcome.emitted : EmitOutcome.failed;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitLookahead(ref const Grammar grammar, ref CompiledGrammar compiled, ExprId childId, size_t depth, bool positive, bool insideToken) @trusted {
	if (positive) {
		immutable oneByte = singleByteLiteral(grammar, childId);
		if (oneByte >= 0)
			return emitInstruction(compiled, OpCode.peekByte, grammar.expressions[childId].first, cast(ushort) oneByte);
	} else {
		const childNode = grammar.expressions[childId];
		if (childNode.kind == ExprKind.anyChar)
			return emitInstruction(compiled, OpCode.matchEof);
		if (childNode.kind == ExprKind.literal)
			return emitInstruction(compiled, OpCode.notLiteral, childNode.first);
		immutable directClass = resolveDirectCharClass(grammar, compiled, childId, insideToken, 0);
		if (directClass != uint.max)
			return emitInstruction(compiled, OpCode.notCharClass, directClass);
		immutable kwOutcome = tryEmitNotKeywordSet(grammar, compiled, childId, insideToken);
		if (kwOutcome == EmitOutcome.failed) return false;
		if (kwOutcome == EmitOutcome.emitted) return true;
	}
	FirstGuardResult guard;
	if (!positive) {
		guard = emitFirstGuard(grammar, compiled, childId);
		if (!guard.ok) return false;
	}
	immutable choicePc = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.choice, 0, 0, positive ? 0 : 1)) return false;
	if (!emitExpr(grammar, compiled, childId, depth + 1, insideToken, true)) return false;
	if (positive) {
		immutable backPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitInstruction(compiled, OpCode.backCommit, 0)) return false;
		compiled.code[choicePc].operand = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitInstruction(compiled, OpCode.throwLabel, invalidLabel, 0, 1)) return false;
		compiled.code[backPc].operand = cast(uint) fp.dynarray.size(compiled.code);
		return true;
	}
	if (!emitInstruction(compiled, OpCode.failTwice)) return false;
	immutable afterNot = cast(uint) fp.dynarray.size(compiled.code);
	compiled.code[choicePc].operand = afterNot;
	if (guard.guardPc != noTarget) compiled.code[guard.guardPc].operand = afterNot;
	return true;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool emitRecoverExpr(ref const Grammar grammar, ref CompiledGrammar compiled, const ExprNode node, size_t depth, bool insideToken, bool inChoice) @trusted {
	immutable pushPc = cast(uint) fp.dynarray.size(compiled.code);
	immutable compactLabel = node.second == invalidLabel ? ushort.max : cast(ushort) node.second;
	if (!emitInstruction(compiled, OpCode.pushRecover, 0, compactLabel)) return false;
	if (!emitExpr(grammar, compiled, node.first, depth + 1, insideToken, inChoice)) return false;
	if (!emitInstruction(compiled, OpCode.popRecover)) return false;
	immutable doneJump = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitInstruction(compiled, OpCode.jump, 0)) return false;
	compiled.code[pushPc].operand = cast(uint) fp.dynarray.size(compiled.code);
	if (!emitExpr(grammar, compiled, node.third, depth + 1, insideToken, inChoice)) return false;
	compiled.code[doneJump].operand = cast(uint) fp.dynarray.size(compiled.code);
	return true;
}

private bool charClassMatchesNonAscii(ref const CompiledGrammar compiled, uint classIndex) @trusted {
	const span = compiled.charClasses[classIndex];
	if (span.negation == NegationMode.negated) return true;
	if ((span.unicodePosMask | span.unicodeNegMask) != 0) {
		immutable leads = fp.string.unicode.utf8LeadByteMask(span.unicodePosMask, span.unicodeNegMask);
		if ((leads[2] | leads[3]) != 0) return true;
	}
	foreach (i; 0 .. span.count) {
		if (compiled.charRanges[span.start + i][1] >= 128) return true;
	}
	return false;
}

private std.typecons.Nullable!FastTriviaSpec tryBuildFastTriviaSpec(ref const Grammar grammar, ref CompiledGrammar compiled, RuleId ruleId) @trusted {
	const rule = &grammar.rules[ruleId];
	if (rule.role != RuleRole.trivia || rule.recoveryExpr != invalidExpr || rule.actionKind != ActionKind.none || rule.bodyExpr == invalidExpr)
		return typeof(return).init;
	if (fp.string.size(rule.expectLabel) > 0 || fp.string.size(rule.hookName) > 0 || rule.layoutScope != LayoutScopeKind.none || rule.flagScopeMode != FlagScopeMode.none)
		return typeof(return).init;
	const bodyNode = grammar.expressions[rule.bodyExpr];
	if (bodyNode.kind != ExprKind.zeroOrMore) return typeof(return).init;
	const innerId = bodyNode.first;
	const innerNode = grammar.expressions[innerId];

	uint wsClass = resolveDirectCharClass(grammar, compiled, innerId, true, 0);
	ByteSet bailoutSet;
	if (wsClass == uint.max) {
		if (innerNode.kind != ExprKind.choice || innerNode.second < 2) return typeof(return).init;
		wsClass = resolveDirectCharClass(grammar, compiled, grammar.children[innerNode.first], true, 0);
		if (wsClass == uint.max) return typeof(return).init;
		foreach (i; 1 .. innerNode.second) {
			immutable altFirst = exprFirst(grammar, compiled, grammar.children[innerNode.first + i], 0);
			if (altFirst.nullable) return typeof(return).init;
			cast(void) byteSetUnionBytes(bailoutSet, altFirst);
		}
	}
	const wsSpan = compiled.charClasses[wsClass];
	if ((wsSpan.asciiBits[0] & bailoutSet.bits[0]) != 0 || (wsSpan.asciiBits[1] & bailoutSet.bits[1]) != 0)
		return typeof(return).init;
	FastTriviaSpec spec;
	spec.wsAsciiBits = wsSpan.asciiBits;
	spec.bailoutAsciiBits = [bailoutSet.bits[0], bailoutSet.bits[1]];
	spec.ruleId = ruleId;
	spec.bailOnNonAscii = (bailoutSet.bits[2] | bailoutSet.bits[3]) != 0 || charClassMatchesNonAscii(compiled, wsClass);
	spec.hasHighAscii = (wsSpan.asciiBits[1] | bailoutSet.bits[1]) != 0;
	return typeof(return)(spec);
}

// bounded: depth is capped at `maxExpressionDepth`
private bool exprHasNonTriviaRule(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return true;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case ExprKind.empty:
		case ExprKind.anyChar:
		case ExprKind.literal:
		case ExprKind.charClass:
		case ExprKind.cut:
		case ExprKind.labeledFail:
		case ExprKind.lexicalHook:
		case ExprKind.never:
		case ExprKind.backref:
		case ExprKind.layoutOp:
		case ExprKind.failMessage:
		case ExprKind.namedHook:
		case ExprKind.reservedWord:
			return false;
		case ExprKind.ruleRef:
			const target = &grammar.rules[node.first];
			if (target.recoveryExpr != invalidExpr || target.actionKind != ActionKind.none) return true;
			if (target.role == RuleRole.trivia) return false;
			if (target.role == RuleRole.inlined && fp.string.size(target.hookName) == 0)
				return exprHasNonTriviaRule(grammar, target.bodyExpr, depth + 1);
			return true;
		case ExprKind.pratt:
		case ExprKind.field:
			return true;
		case ExprKind.optional:
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.capture:
		case ExprKind.contextScope:
			return exprHasNonTriviaRule(grammar, node.first, depth + 1);
		case ExprKind.recover:
			return exprHasNonTriviaRule(grammar, node.first, depth + 1) || exprHasNonTriviaRule(grammar, node.third, depth + 1);
		case ExprKind.sequence:
		case ExprKind.choice:
			foreach (i; 0 .. node.second)
				if (exprHasNonTriviaRule(grammar, grammar.children[node.first + i], depth + 1)) return true;
			return false;
	}
}

private void populateTokenPairKeywords(ref const CompiledGrammar compiled, uint kwIndex, ref TokenPairSpec spec) @trusted {
	const kw = &compiled.keywordSets[kwIndex];
	size_t minLen = size_t.max;
	foreach (i; 0 .. kw.literalCount) {
		immutable literalSize = fp.string.size(compiled.literals[compiled.keywordLiterals[kw.literalStart + i]]);
		if (literalSize < minLen) minLen = literalSize;
	}
	ulong[2] pairBits = [0, 0];
	if (minLen <= 1) {
		pairBits = [ulong.max, ulong.max];
	} else {
		foreach (i; 0 .. kw.literalCount) {
			const lit = fp.string.slice(compiled.literals[compiled.keywordLiterals[kw.literalStart + i]]);
			immutable uint hash = minLen >= 3
				? ((cast(uint) cast(ubyte) lit[0] * 23u + cast(uint) cast(ubyte) lit[1] * 7u + cast(uint) cast(ubyte) lit[2]) & 127u)
				: ((((cast(uint) cast(ubyte) lit[0] << 4) + cast(uint) cast(ubyte) lit[0]) ^ cast(uint) cast(ubyte) lit[1]) & 127u);
			pairBits[hash >> 6] |= 1UL << (hash & 63);
		}
	}
	spec.kwPairHashBits = pairBits;
	spec.kwMinLen = minLen >= 255 ? 255 : cast(ubyte) minLen;
}

private ubyte[256] buildFastTriviaTable(in FastTriviaSpec spec) {
	ubyte[256] table;
	foreach (byteVal; 0 .. 128) {
		immutable wordIdx = byteVal >> 6;
		immutable bit = 1UL << (byteVal & 63);
		if ((spec.wsAsciiBits[wordIdx] & bit) != 0) table[byteVal] = 1;
		else if ((spec.bailoutAsciiBits[wordIdx] & bit) != 0) table[byteVal] = 2;
		else table[byteVal] = 0;
	}
	immutable nonAsciiClass = spec.bailOnNonAscii ? cast(ubyte) 2 : cast(ubyte) 0;
	foreach (byteVal; 128 .. 256)
		table[byteVal] = nonAsciiClass;
	return table;
}

private EmitOutcome tryBuildTokenPairSpec(ref const Grammar grammar, ref CompiledGrammar compiled, RuleId ruleId) @trusted {
	const rule = &grammar.rules[ruleId];
	if (!compiled.rules[ruleId].isSimpleToken || rule.bodyExpr == invalidExpr) return EmitOutcome.none;
	ExprId mainExpr = rule.bodyExpr;
	bool hasBailTwo = false;
	ubyte bailFirst = 0;
	ubyte bailSecond = 0;
	const rootNode = grammar.expressions[mainExpr];
	if (rootNode.kind == ExprKind.choice && rootNode.second == 2) {
		immutable alt0 = grammar.children[rootNode.first];
		immutable packed = leadingTwoBytes(grammar, alt0, 0);
		if (packed == uint.max || exprFirst(grammar, compiled, alt0, 0).nullable) return EmitOutcome.none;
		hasBailTwo = true;
		bailFirst = cast(ubyte)(packed & 0xFF);
		bailSecond = cast(ubyte)((packed >> 8) & 0xFF);
		mainExpr = grammar.children[rootNode.first + 1];
	}
	const seqNode = grammar.expressions[mainExpr];
	if (seqNode.kind != ExprKind.sequence || (seqNode.second != 2 && seqNode.second != 3)) return EmitOutcome.none;
	uint kwIndex = noTarget;
	size_t classPos = 0;
	if (seqNode.second == 3) {
		const negNode = grammar.expressions[grammar.children[seqNode.first]];
		if (negNode.kind != ExprKind.notPredicate) return EmitOutcome.none;
		immutable builtKw = tryBuildKeywordSet(grammar, compiled, negNode.first, true);
		if (builtKw.outcome == EmitOutcome.failed) return EmitOutcome.failed;
		if (builtKw.outcome != EmitOutcome.emitted) return EmitOutcome.none;
		kwIndex = builtKw.specIndex;
		classPos = 1;
	}
	immutable firstExpr = grammar.children[seqNode.first + classPos];
	const starNode = grammar.expressions[grammar.children[seqNode.first + classPos + 1]];
	if (starNode.kind != ExprKind.zeroOrMore) return EmitOutcome.none;
	immutable firstClass = resolveDirectCharClass(grammar, compiled, firstExpr, true, 0);
	immutable contClass = resolveDirectCharClass(grammar, compiled, starNode.first, true, 0);
	if (firstClass == uint.max || contClass == uint.max) return EmitOutcome.none;

	TokenPairSpec spec;
	spec.firstAsciiBits = compiled.charClasses[firstClass].asciiBits;
	spec.contAsciiBits = compiled.charClasses[contClass].asciiBits;
	if (kwIndex != noTarget) populateTokenPairKeywords(compiled, kwIndex, spec);
	spec.keywordSetIndex = kwIndex;
	spec.ruleId = ruleId;
	spec.bailFirstByte = bailFirst;
	spec.bailSecondByte = bailSecond;
	spec.hasBailTwoBytes = hasBailTwo;
	ubyte[256] contTable;
	immutable ulong[2] kwFirst = kwIndex != noTarget ? compiled.keywordSets[kwIndex].firstAsciiBits : [0UL, 0UL];
	foreach (byteVal; 0 .. 128) {
		immutable wordIdx = byteVal >> 6;
		immutable bit = 1UL << (byteVal & 63);
		ubyte flags = 0;
		if ((spec.contAsciiBits[wordIdx] & bit) != 0) flags |= 0x01;
		if ((spec.firstAsciiBits[wordIdx] & bit) != 0) flags |= 0x04;
		if ((kwFirst[wordIdx] & bit) != 0) flags |= 0x08;
		if (hasBailTwo && byteVal == bailFirst) flags |= 0x10;
		contTable[byteVal] = flags;
	}
	foreach (byteVal; 128 .. 256)
		contTable[byteVal] = 0x02;
	immutable specIndex = cast(uint) fp.dynarray.size(compiled.tokenPairs);
	if (!fp.dynarray.pushBack(compiled.tokenPairs, spec)) return EmitOutcome.failed;
	if (!fp.dynarray.pushBack(compiled.tokenPairContTables, contTable)) {
		cast(void) fp.dynarray.resize(compiled.tokenPairs, specIndex);
		return EmitOutcome.failed;
	}
	compiled.rules[ruleId].tokenPairIndex = specIndex;
	return EmitOutcome.emitted;
}

// bounded: depth is capped at `maxExpressionDepth`
private bool exprNeedsRuleScope(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return false;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case ExprKind.capture:
			return node.third == CaptureScopeKind.local || exprNeedsRuleScope(grammar, node.first, depth + 1);
		case ExprKind.contextScope:
		case ExprKind.empty:
		case ExprKind.anyChar:
		case ExprKind.literal:
		case ExprKind.charClass:
		case ExprKind.ruleRef:
		case ExprKind.cut:
		case ExprKind.labeledFail:
		case ExprKind.pratt:
		case ExprKind.lexicalHook:
		case ExprKind.never:
		case ExprKind.backref:
		case ExprKind.layoutOp:
		case ExprKind.failMessage:
		case ExprKind.namedHook:
		case ExprKind.reservedWord:
			return false;
		case ExprKind.optional:
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.field:
			return exprNeedsRuleScope(grammar, node.first, depth + 1);
		case ExprKind.recover:
			return exprNeedsRuleScope(grammar, node.first, depth + 1) || exprNeedsRuleScope(grammar, node.third, depth + 1);
		case ExprKind.sequence:
		case ExprKind.choice:
			foreach (i; 0 .. node.second)
				if (exprNeedsRuleScope(grammar, grammar.children[node.first + i], depth + 1)) return true;
			return false;
	}
}

// bounded: depth is capped at `maxExpressionDepth`
private bool exprReadsEnclosingContext(ref const Grammar grammar, ExprId exprId, size_t depth) @trusted {
	if (exprId == invalidExpr || depth >= maxExpressionDepth) return false;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case ExprKind.layoutOp:
			return node.first != LayoutOpKind.sol;
		case ExprKind.empty:
		case ExprKind.anyChar:
		case ExprKind.literal:
		case ExprKind.charClass:
		case ExprKind.ruleRef:
		case ExprKind.cut:
		case ExprKind.labeledFail:
		case ExprKind.pratt:
		case ExprKind.lexicalHook:
		case ExprKind.never:
		case ExprKind.backref:
		case ExprKind.failMessage:
		case ExprKind.namedHook:
		case ExprKind.reservedWord:
			return false;
		case ExprKind.optional:
		case ExprKind.zeroOrMore:
		case ExprKind.oneOrMore:
		case ExprKind.andPredicate:
		case ExprKind.notPredicate:
		case ExprKind.token:
		case ExprKind.capture:
		case ExprKind.contextScope:
		case ExprKind.field:
			return exprReadsEnclosingContext(grammar, node.first, depth + 1);
		case ExprKind.recover:
			return exprReadsEnclosingContext(grammar, node.first, depth + 1) || exprReadsEnclosingContext(grammar, node.third, depth + 1);
		case ExprKind.sequence:
		case ExprKind.choice:
			foreach (i; 0 .. node.second)
				if (exprReadsEnclosingContext(grammar, grammar.children[node.first + i], depth + 1)) return true;
			return false;
	}
}

private bool emitSingleRuleBody(ref const Grammar grammar, ref CompiledGrammar compiled, size_t ruleIndex, bool insideToken) @trusted {
	const rule = &grammar.rules[ruleIndex];
	if (fp.string.size(rule.hookName) > 0) {
		immutable resolvedHook = findHookByName(grammar, fp.string.slice(rule.hookName));
		return resolvedHook != noHook && emitInstruction(compiled, OpCode.lexicalHook, resolvedHook);
	}
	immutable needsScope = rule.layoutScope != LayoutScopeKind.none || rule.flagScopeMode != FlagScopeMode.none || exprNeedsRuleScope(grammar, rule.bodyExpr, 0);
	if (needsScope && !emitInstruction(compiled, OpCode.scopeEnter)) return false;
	if (rule.layoutScope == LayoutScopeKind.align_ && !emitInstruction(compiled, OpCode.layoutOp, invalidFlag, cast(ushort) LayoutOpKind.alignCol)) return false;
	if (rule.layoutScope == LayoutScopeKind.indent && !emitInstruction(compiled, OpCode.layoutOp, invalidFlag, cast(ushort) LayoutOpKind.indentMore)) return false;
	if (rule.flagScopeMode == FlagScopeMode.enable && !emitInstruction(compiled, OpCode.layoutOp, rule.withFlag, cast(ushort) LayoutOpKind.setFlag)) return false;
	if (rule.flagScopeMode == FlagScopeMode.disable && !emitInstruction(compiled, OpCode.layoutOp, rule.withFlag, cast(ushort) LayoutOpKind.clearFlag)) return false;
	if (!emitExpr(grammar, compiled, rule.bodyExpr, 0, insideToken, false)) return false;
	if (needsScope && !emitInstruction(compiled, OpCode.scopeExit)) return false;
	return true;
}

private void scanCompiledFeatures(ref CompiledGrammar compiled) @trusted {
	foreach (i; 0 .. fp.dynarray.size(compiled.hooks)) {
		if (compiled.hooks[i].contextCallback !is null) compiled.usesContextState = true;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.code)) {
		immutable opcode = compiled.code[i].opcode;
		if (opcode == OpCode.scopeEnter || opcode == OpCode.captureBegin || opcode == OpCode.matchBackref || opcode == OpCode.scanUntilBackref || opcode == OpCode.layoutOp)
			compiled.usesContextState = true;
		if (opcode == OpCode.fieldBegin || opcode == OpCode.fieldEnd)
			compiled.hasFields = true;
	}
}

private bool analyzeCompiledRules(ref const Grammar grammar, ref CompiledGrammar compiled) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		const rule = &grammar.rules[i];
		immutable hasSpecial = fp.string.size(rule.expectLabel) > 0 || fp.string.size(rule.hookName) > 0 || rule.layoutScope != LayoutScopeKind.none || rule.flagScopeMode != FlagScopeMode.none;
		compiled.rules[i].isContextDependent = rule.layoutScope != LayoutScopeKind.none || rule.flagScopeMode != FlagScopeMode.none || exprReadsEnclosingContext(grammar, rule.bodyExpr, 0);
		compiled.rules[i].isLeafTrivia = rule.role == RuleRole.trivia && !hasSpecial
			&& (!exprHasNestedRule(grammar, rule.bodyExpr, 0) || rule.semanticKind != SemanticKind.none);
		compiled.rules[i].isPureTrivia = rule.role == RuleRole.trivia && !hasSpecial && rule.actionKind == ActionKind.none && rule.recoveryExpr == invalidExpr && !exprHasNonTriviaRule(grammar, rule.bodyExpr, 0);
		compiled.rules[i].isSimpleToken = rule.role == RuleRole.token && !hasSpecial && rule.actionKind == ActionKind.none && rule.recoveryExpr == invalidExpr && !exprHasNestedRule(grammar, rule.bodyExpr, 0);
		if (compiled.rules[i].isSimpleToken && rule.bodyExpr != invalidExpr) {
			immutable singleLit = singleByteLiteral(grammar, rule.bodyExpr);
			if (singleLit >= 0) {
				compiled.rules[i].singleByteTokenLit = grammar.expressions[rule.bodyExpr].first;
			} else {
				const bodyNode = grammar.expressions[rule.bodyExpr];
				if (bodyNode.kind == ExprKind.choice && bodyNode.second > 0) {
					immutable firstByte = singleByteLiteral(grammar, grammar.children[bodyNode.first]);
					if (firstByte > 0 && firstByte < 128)
						compiled.rules[i].fastFirstByte = cast(ubyte) firstByte;
				}
				if (tryBuildTokenPairSpec(grammar, compiled, cast(RuleId) i) == EmitOutcome.failed)
					return false;
			}
		}
		immutable spec = tryBuildFastTriviaSpec(grammar, compiled, cast(RuleId) i);
		if (!spec.isNull) {
			immutable specIndex = cast(uint) fp.dynarray.size(compiled.fastTrivia);
			if (!fp.dynarray.pushBack(compiled.fastTrivia, spec.get)) return false;
			if (!fp.dynarray.pushBack(compiled.fastTriviaTables, buildFastTriviaTable(spec.get))) {
				cast(void) fp.dynarray.resize(compiled.fastTrivia, specIndex);
				return false;
			}
			compiled.rules[i].fastTriviaIndex = specIndex;
		}
	}
	return true;
}

private bool emitAllBytecode(ref const Grammar grammar, ref CompiledGrammar compiled, const(ByteSet)[] slotFirsts) @trusted {
	cast(void) slotFirsts;
	if (!analyzeCompiledRules(grammar, compiled)) return false;
	if (!emitInstruction(compiled, OpCode.call, grammar.startRule)) return false;
	if (!emitInstruction(compiled, OpCode.halt)) return false;
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		immutable insideToken = grammar.rules[i].role == RuleRole.token || compiled.rules[i].isLeafTrivia;
		compiled.rules[i].entryPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitSingleRuleBody(grammar, compiled, i, insideToken)) return false;
		if (!emitInstruction(compiled, OpCode.ret)) return false;
		if (grammar.rules[i].recoveryExpr != invalidExpr) {
			compiled.rules[i].recoveryPc = cast(uint) fp.dynarray.size(compiled.code);
			if (!emitExpr(grammar, compiled, grammar.rules[i].recoveryExpr, 0, insideToken, false)) return false;
			if (!emitInstruction(compiled, OpCode.ret)) return false;
		}
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.prattOperators)) {
		const exprId = compiled.prattOperators[i].operatorExpr;
		if (exprId == invalidExpr) continue;
		compiled.prattOperators[i].operatorPc = cast(uint) fp.dynarray.size(compiled.code);
		if (!emitExpr(grammar, compiled, exprId, 0, false, false)) return false;
		if (!emitInstruction(compiled, OpCode.ret)) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(compiled.code)) {
		if (compiled.code[i].opcode == OpCode.callToken || compiled.code[i].opcode == OpCode.callTokenTrivia)
			compiled.code[i].operand = compiled.rules[compiled.code[i].aux].entryPc;
	}
	scanCompiledFeatures(compiled);
	return true;
}


// --- tests -------------------------------------------------------------------

version(unittest) static import fp.testing;

@system unittest {
	// Predictive dispatch triggers on disjoint FIRST sets, and static linter warns on prefix shadowing and uncommitted keywords.
	Grammar grammar;
	scope(exit) free(grammar);
	immutable start = addRule(grammar, "start");
	immutable stmt = addRule(grammar, "stmt");
	immutable shadowed = addRule(grammar, "shadowed");

	immutable ExprId[2] kwSeq = [exprLiteral(grammar, "export"), exprLiteral(grammar, "x")];
	immutable ExprId[2] disjointAlts = [exprSequence(grammar, kwSeq[]), exprLiteral(grammar, "1")];
	setRuleBody(grammar, stmt, exprChoice(grammar, disjointAlts[]));

	immutable ExprId[2] shadowAlts = [exprLiteral(grammar, "="), exprLiteral(grammar, "==")];
	setRuleBody(grammar, shadowed, exprChoice(grammar, shadowAlts[]));

	immutable ExprId[2] startSeq = [exprRuleRef(grammar, stmt), exprRuleRef(grammar, shadowed)];
	setRuleBody(grammar, start, exprSequence(grammar, startSeq[]));
	setStartRule(grammar, start);

	auto compiled = compileGrammar(grammar);
	scope(exit) free(compiled);
	assert(compiled.ok, "valid grammar compiles cleanly");
	assert(validateInvariants(compiled), "compiled grammar passes invariants");
	assert(fp.dynarray.size(compiled.predictTables) >= 1, "disjoint choice emits a predictive dispatch table");
	assert(byteSetContains(compiled.rules[stmt].followSet, '='), "FOLLOW(stmt) contains lead byte of shadowed");

	bool sawShadow = false;
	bool sawUncommitted = false;
	foreach (i; 0 .. fp.dynarray.size(compiled.warnings)) {
		if (compiled.warnings[i].kind == WarningKind.prefixShadowing) sawShadow = true;
		if (compiled.warnings[i].kind == WarningKind.uncommittedKeyword) sawUncommitted = true;
	}
	assert(sawShadow, "linter reports prefix shadowing on '=' before '=='");
	assert(sawUncommitted, "linter reports uncommitted keyword on 'export' sequence");
}

@system unittest {
	// Left-recursive and undefined grammars fail compilation with explicit warnings.
	Grammar leftRec;
	scope(exit) free(leftRec);
	immutable rule = addRule(leftRec, "loop");
	immutable ExprId[2] sequence = [exprRuleRef(leftRec, rule), exprLiteral(leftRec, "+")];
	setRuleBody(leftRec, rule, exprSequence(leftRec, sequence[]));
	setStartRule(leftRec, rule);
	auto bad = compileGrammar(leftRec);
	scope(exit) free(bad);
	assert(!bad.ok, "left-recursive grammar is rejected");
	assert(fp.dynarray.size(bad.warnings) >= 1, "left-recursion warning is recorded");
	assert(bad.warnings[0].kind == WarningKind.leftRecursion, "warning kind identifies left recursion");
}

@system unittest {
	// Allocation refusal during compilation cleans up without leaking.
	Grammar grammar;
	scope(exit) free(grammar);
	immutable start = addRule(grammar, "start");
	immutable ExprId[2] alts = [exprLiteral(grammar, "alpha"), exprLiteral(grammar, "beta")];
	setRuleBody(grammar, start, exprChoice(grammar, alts[]));
	setStartRule(grammar, start);

	for (size_t budget = 0; budget < 64; ++budget) {
		immutable previous = fp.testing.limitAllocations(budget);
		auto compiled = compileGrammar(grammar);
		fp.testing.restoreAllocator(previous);
		immutable ok = compiled.ok;
		free(compiled);
		if (ok) break;
	}
}

@system unittest {
	// Static checks catch unbound backreferences and undefined `@hook(name)`, while `slotFirsts` keeps `RawString` predictive and triggers `scanUntilBackref`.
	Grammar grammar;
	scope(exit) free(grammar);
	immutable start = addRule(grammar, "start");
	immutable rawStr = addRule(grammar, "RawString");
	immutable strLit = addRule(grammar, "StringLit");
	immutable unboundSlot = internCaptureSlot(grammar, "missing_slot");
	immutable quoteSlot = internCaptureSlot(grammar, "q");
	assert(unboundSlot != invalidCaptureSlot, "unbound capture slot interns");
	assert(quoteSlot != invalidCaptureSlot, "quote capture slot interns");

	// Build RawString <- $q=('"""' '"'*) (!($q !'"') ('"'+ / .))* $q !'"'
	immutable ExprId[2] openSeq = [exprLiteral(grammar, "\"\"\""), exprZeroOrMore(grammar, exprLiteral(grammar, "\""))];
	immutable openCapture = exprCapture(grammar, exprSequence(grammar, openSeq[]), quoteSlot);
	immutable ExprId[2] closeGuardSeq = [exprBackref(grammar, quoteSlot), exprNot(grammar, exprLiteral(grammar, "\""))];
	immutable ExprId[2] stepAlts = [exprOneOrMore(grammar, exprLiteral(grammar, "\"")), exprAnyChar(grammar)];
	immutable ExprId[2] loopBodySeq = [exprNot(grammar, exprSequence(grammar, closeGuardSeq[])), exprChoice(grammar, stepAlts[])];
	immutable ExprId[4] rawSeq = [
		openCapture,
		exprZeroOrMore(grammar, exprSequence(grammar, loopBodySeq[])),
		exprBackref(grammar, quoteSlot),
		exprNot(grammar, exprLiteral(grammar, "\"")),
	];
	setRuleBody(grammar, rawStr, exprSequence(grammar, rawSeq[]));
	setRuleBody(grammar, strLit, exprLiteral(grammar, "'x'"));

	immutable ExprId[4] startAlts = [
		exprRuleRef(grammar, rawStr),
		exprRuleRef(grammar, strLit),
		exprBackref(grammar, unboundSlot),
		exprNamedHook(grammar, "unregistered_hook"),
	];
	setRuleBody(grammar, start, exprChoice(grammar, startAlts[]));
	setStartRule(grammar, start);

	auto compiled = compileGrammar(grammar);
	scope(exit) free(compiled);
	assert(!compiled.ok, "undefined @hook(name) rejects compilation with an error warning");

	bool sawUndefinedHook = false;
	foreach (i; 0 .. fp.dynarray.size(compiled.warnings)) {
		if (compiled.warnings[i].kind == WarningKind.undefinedHook) sawUndefinedHook = true;
	}
	assert(sawUndefinedHook, "compiler reports WarningKind.undefinedHook for unregistered @hook(name)");

	// Register the hook so compilation succeeds and verify unboundBackref warning, slotFirsts, and scanUntilBackref peephole.
	static LexicalMatch dummyHook(const(char)[], size_t, void*) @nogc nothrow {
		return LexicalMatch.init;
	}
	assert(registerLexicalHook(grammar, "unregistered_hook", &dummyHook) != noHook, "hook registers");
	auto compiledOk = compileGrammar(grammar);
	scope(exit) free(compiledOk);
	assert(compiledOk.ok, "grammar compiles once hook is registered");
	assert(compiledOk.usesContextState, "compiled grammar records usesContextState");
	assert(!compiledOk.hasFields, "compiled grammar records !hasFields");

	bool sawUnbound = false;
	foreach (i; 0 .. fp.dynarray.size(compiledOk.warnings)) {
		if (compiledOk.warnings[i].kind == WarningKind.unboundBackref) sawUnbound = true;
	}
	assert(sawUnbound, "static linter reports WarningKind.unboundBackref");
	assert(byteSetContains(compiledOk.rules[rawStr].firstSet, '"'), "RawString FIRST set contains '\"'");
	assert(!byteSetContains(compiledOk.rules[rawStr].firstSet, 'a'), "RawString FIRST set excludes unrelated bytes");

	bool sawScanUntil = false;
	foreach (i; 0 .. fp.dynarray.size(compiledOk.code)) {
		if (compiledOk.code[i].opcode == OpCode.scanUntilBackref) sawScanUntil = true;
	}
	assert(sawScanUntil, "DOIR raw string loop compiles to OpCode.scanUntilBackref peephole");
}
