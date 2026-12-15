/// Parsing-Machine bytecode VM with cut/commit, labeled failure recovery preserving partial CST nodes, built-in Pratt precedence climbing, lexical hooks, bounded 1-2 token automatic typo repair, and ECRS-backed incremental reparsing.
module parse.vm;

static import ecrs.context;
static import ecrs.registry;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.string.ascii;
static import fp.string.unicode;
static import fp.string.utf;
static import parse.cst;
static import parse.grammar;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum rule call-stack nesting depth allowed during parsing.
enum size_t maxCallDepth = 2048;

/// Maximum choice-stack nesting depth allowed during parsing.
enum size_t maxChoiceDepth = 4096;

/// Maximum recovery handler nesting depth allowed during parsing.
enum size_t maxRecoverDepth = 1024;

/// Maximum VM step budget per parse by default.
enum size_t defaultMaxSteps = 8_000_000;

/// Maximum syntax diagnostics recorded per parse before suppressing cascading errors.
enum size_t maxDiagnosticsPerParse = 128;

/// Maximum VM steps executed inside a single bounded typo-repair probe.
enum size_t maxRepairProbeSteps = 96;

/// Maximum number of automatic typo repairs permitted per parse.
enum size_t maxRepairAttempts = 16;

/// Maximum number of rule ids stored in a failure fingerprint suffix.
enum size_t maxRuleStackSuffix = 4;

/// Maximum number of metavariable capture slots in a Tier-2 error production.
enum size_t maxMetaCaptures = 16;

/// Controls whether bounded 1-2 token automatic typo repair runs on committed failures.
enum RepairPolicy : ubyte {
	enabled, /// Try bounded 1-2 token insertion, substitution, deletion, and transposition before panic sync.
	disabled, /// Skip automatic typo repair and recover directly via handlers or panic sync.
}

/// Snapshot of a syntax failure site passed to `RecoveryAdvisor` callbacks (such as `parse.fixit`).
struct FailureContext {
	size_t failureOffset = 0; /// Byte offset where the failure occurred.
	size_t ruleStartOffset = 0; /// Start byte offset of the failing rule.
	size_t unexpectedEndOffset = 0; /// End byte offset of the unexpected token at `failureOffset`.
	const(char)[] expectedText; /// Expected literal or rule name, if available.
	const(char)[] unexpectedText; /// Slice of the unexpected token at `failureOffset`.
	parse.grammar.RuleId[maxRuleStackSuffix] ruleStack; /// Innermost-last suffix of active rule ids.
	ubyte ruleStackLength = 0; /// Number of valid entries in `ruleStack`.
	parse.grammar.LabelId label = parse.grammar.invalidLabel; /// Labeled failure id, if any.
}

/// Result returned by a `RecoveryAdvisor.tryErrorProduction` callback.
struct ErrorProductionMatch {
	size_t endOffset = 0; /// Exclusive byte offset consumed by the matched error production.
	parse.cst.DiagnosticInfo diagnostic; /// Owned diagnostic and quick-fix to record in the ECRS store.
	bool matched = false; /// True if an error production matched.
}

/// Callback attempting Tier-2 failure-only error productions on a committed failure.
alias TryErrorProductionFn = ErrorProductionMatch function(void* userData, ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ref const FailureContext context, ref fp.dynarray.DynamicArray!(parse.cst.ParseEvent) events) @nogc nothrow;

/// Callback enriching a diagnostic from Tier-1 failure fingerprints, returning true on match.
alias MatchFingerprintFn = bool function(void* userData, const(char)[] source, ref const FailureContext context, ref parse.cst.DiagnosticInfo diagnostic) @nogc nothrow;

/// Optional failure-only advisor callbacks plugged in by `parse.fixit` (never invoked on valid code).
struct RecoveryAdvisor {
	TryErrorProductionFn tryErrorProduction = null; /// Tier-2 failure-only error production hook.
	MatchFingerprintFn matchFingerprint = null; /// Tier-1 failure fingerprint lookup hook.
	void* userData = null; /// Opaque pointer forwarded to advisor callbacks.
}

/// Runtime options controlling parsing limits, automatic typo repair, and optional fix-it advisors.
struct ParseOptions {
	size_t maxSteps = defaultMaxSteps; /// Hard VM step bound guaranteeing termination.
	RepairPolicy repair = RepairPolicy.enabled; /// Whether bounded 1-2 token typo repair is active.
	parse.cst.CstStorageMode storageMode = parse.cst.CstStorageMode.compact; /// Compact structural-entities + `DocumentTokens` (default) or expanded leaf entities.
	RecoveryAdvisor advisor; /// Optional failure-only advisor (zero cost on valid inputs).
}

/// Telemetry reported by `parseIncremental`.
struct IncrementalStats {
	size_t reusedNodes = 0; /// Existing CST entities retained in place with unchanged `EntityId`s.
	size_t reparsedNodes = 0; /// New CST entities created for the reparsed anchor.
	size_t reparsedBytes = 0; /// Bytes actually executed by the VM.
	size_t totalBytes = 0; /// Total byte length of the updated document.
	bool fellBackToFull = false; /// True if the edit required a full-document reparse.
}

/// Output of `parseInto` when parsing directly into a caller-supplied `ecrs.context.Context`.
struct ParseIntoResult {
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity; /// Root CST entity inside the caller's ECRS store.
	size_t stepsExecuted = 0; /// Total bytecode steps executed.
	size_t errorCount = 0; /// Number of error diagnostics attached to `root`.
	bool ok = false; /// True if the parse succeeded with zero errors and no allocation refusal.
	bool allocationFailed = false; /// True if an allocation was refused.
}

/// Output of `parseIncremental`, combining the updated CST root and parse status with incremental reuse telemetry.
struct IncrementalResult {
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity; /// Root CST entity inside the caller's ECRS store.
	size_t stepsExecuted = 0; /// Total bytecode steps executed.
	size_t errorCount = 0; /// Number of error diagnostics attached to `root`.
	IncrementalStats stats; /// Incremental reuse and reparsed-byte telemetry.
	bool ok = false; /// True if the reparse succeeded with zero errors and no allocation refusal.
	bool allocationFailed = false; /// True if an allocation was refused.
}

/// Self-contained parse output owning a `parse.cst.SyntaxTree` (ECRS store + root entity).
/// Release with `scope(exit) free(result)`.
struct ParseResult {
	parse.cst.SyntaxTree tree; /// ECRS-backed lossless CST holding nodes, `DocumentSource`, and diagnostics.
	size_t stepsExecuted = 0; /// Total bytecode steps executed.
	size_t errorCount = 0; /// Number of error diagnostics attached to `tree.root`.
	bool ok = false; /// True if the parse succeeded with zero errors and no allocation refusal.
	bool allocationFailed = false; /// True if an allocation was refused.
}

/// Captured byte range for a metavariable inside a Tier-2 error production.
struct MetaCapture {
	size_t startByte = 0; /// Inclusive start byte in the source.
	size_t endByte = 0; /// Exclusive end byte in the source.
	bool valid = false; /// True if this capture slot matched.
}


// --- lifecycle ---------------------------------------------------------------

/// Releases the ECRS `SyntaxTree` owned by `result`, leaving it empty.
///
/// Params:
///   result = Parse result to release.
///
/// Examples:
/// ---
/// ParseResult result;
/// free(result);
/// assert(!result.ok);
/// ---
void free(ref ParseResult result) {
	parse.cst.free(result.tree);
	result = ParseResult.init;

	assert(!result.ok, "parse result cleared after free");
}


// --- parsing entry points ----------------------------------------------------

/// Parses `source` using `grammar` into a new self-contained ECRS `ParseResult`.
/// Even on invalid syntax, `result.tree` is a valid lossless CST covering 100% of `source`, with all diagnostics and quick-fixes stored as ECRS entities on `result.tree.root`.
///
/// Params:
///   grammar = Compiled grammar to execute.
///   source = UTF-8 source text to parse.
///   options = Optional VM bounds, typo-repair policy, and fix-it advisor.
///
/// Returns: Self-contained `ParseResult`; release with `free`.
///
/// Examples:
/// ---
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'hello' ' ' 'world'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parseDocument(compiled, "hello world");
/// scope(exit) free(parsed);
/// assert(parsed.ok);
/// assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root));
/// ---
ParseResult parseDocument(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ParseOptions options = ParseOptions.init) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before parseDocument");

	ParseResult output;
	output.tree = parse.cst.createSyntaxTree();
	immutable into = parseInto(grammar, output.tree.store, source, grammar.startRule, options);
	output.tree.root = into.root;
	output.stepsExecuted = into.stepsExecuted;
	output.errorCount = into.errorCount;
	output.ok = into.ok;
	output.allocationFailed = into.allocationFailed;
	return output;
}

/// Parses `source` starting at `startRule` directly into the caller's ECRS `store`.
/// Every CST node, `DocumentSource`, diagnostic, and quick-fix is stored in `store` under the returned `root` entity.
///
/// Params:
///   grammar = Compiled grammar to execute.
///   store = Caller-owned ECRS `Context`.
///   source = UTF-8 source text to parse.
///   startRule = Entry rule id (`grammar.startRule` by default).
///   options = Optional VM bounds, typo-repair policy, and fix-it advisor.
///
/// Returns: `ParseIntoResult` containing the root entity, error count, and status.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable parsed = parseInto(compiled, store, "1234", compiled.startRule);
/// assert(parsed.ok);
/// assert(parse.cst.textOf(store, parsed.root, parsed.root) == "1234");
/// ---
ParseIntoResult parseInto(ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, const(char)[] source, parse.grammar.RuleId startRule, ParseOptions options = ParseOptions.init) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before parseInto");
	assert(startRule < fp.dynarray.size(grammar.rules), "startRule exists in compiled grammar");

	ParseIntoResult output;
	VmState state;
	scope(exit) freeVmState(state);
	initVmState(state, &grammar, source, options, false);

	runRuleWithRecovery(state, startRule);
	if (state.allocationFailed) {
		output.allocationFailed = true;
		return output;
	}
	if (!finalizeTopLevelEvents(state, startRule)) {
		output.allocationFailed = true;
		return output;
	}

	immutable materialized = parse.cst.materializeEventsCounted(store, state.events.items[0 .. state.events.count], 0, options.storageMode);
	immutable root = materialized.root;
	if (root == ecrs.registry.invalidEntity) {
		output.allocationFailed = true;
		return output;
	}
	if (!parse.cst.setDocumentSource(store, root, source, materialized.nodeCount)) {
		cast(void) parse.cst.removeSubtree(store, root);
		output.allocationFailed = true;
		return output;
	}
	if (!attachCollectedDiagnostics(store, root, state.diagnostics)) {
		parse.cst.clearDiagnostics(store, root);
		cast(void) parse.cst.removeSubtree(store, root);
		output.allocationFailed = true;
		return output;
	}

	output.root = root;
	output.stepsExecuted = state.stepsExecuted;
	output.errorCount = fp.dynarray.size(state.diagnostics);
	output.ok = output.errorCount == 0 && !state.allocationFailed;

	assert(parse.cst.validateInvariants(store, root), "parsed CST satisfies all ECRS invariants");
	return output;
}

/// Incrementally reparses `store` rooted at `root` after applying `edit`, preserving untouched CST entities and their `EntityId`s whenever a balanced delimiter or top-level anchor encloses the edit.
/// Falls back to a full reparse automatically when an edit crosses structural boundaries.
///
/// Params:
///   grammar = Compiled grammar to execute.
///   store = ECRS `Context` holding the previous document CST.
///   root = Previous root entity; updated in place if a full reparse runs.
///   edit = Byte-range edit applied to `parse.cst.sourceOf(store, root)`.
///   options = Optional VM bounds, typo-repair policy, and fix-it advisor.
///   hooks = Optional CST entity lifecycle callbacks fired on removed, created, modified, or shifted entities.
///
/// Returns: `IncrementalResult` containing the updated root, status, and incremental reuse telemetry.
///
/// Examples:
/// ---
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item*\n@braces\nitem <- '{' [a-z0-9 ]* '}'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parseDocument(compiled, "{a}{b}");
/// scope(exit) free(parsed);
/// immutable updated = parseIncremental(compiled, parsed.tree.store, parsed.tree.root, parse.cst.SourceEdit(1, 2, "xyz"));
/// assert(updated.ok);
/// assert(!updated.stats.fellBackToFull);
/// assert(updated.stats.reusedNodes > 0);
/// ---
IncrementalResult parseIncremental(ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, ref ecrs.registry.EntityId root, parse.cst.SourceEdit edit, ParseOptions options = ParseOptions.init, parse.cst.CstChangeHooks hooks = parse.cst.CstChangeHooks.init) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before parseIncremental");

	IncrementalResult output;
	const previousSource = parse.cst.sourceOf(store, root);
	std.typecons.Nullable!(fp.string.String) updatedText;
	updatedText = parse.cst.applySourceEdit(previousSource, edit);
	if (updatedText.isNull) {
		output.allocationFailed = true;
		return output;
	}
	scope(exit) fp.string.free(updatedText.get);
	const updatedSlice = fp.string.slice(updatedText.get);
	output.stats.totalBytes = updatedSlice.length;

	immutable anchor = parse.cst.findReparseAnchor(store, root, grammar, edit, updatedSlice);
	if (!anchor.isFullReparse && anchor.newEndByte <= updatedSlice.length) {
		const sliceText = updatedSlice[anchor.startByte .. anchor.newEndByte];
		VmState state;
		scope(exit) freeVmState(state);
		initVmState(state, &grammar, sliceText, options, false);
		immutable clean = executeSingleRule(state, anchor.ruleId);
		if (clean && state.offset == sliceText.length && fp.dynarray.size(state.diagnostics) == 0 && !state.allocationFailed) {
			const prevDoc = ecrs.context.findComponent!(parse.cst.DocumentSource)(store, root);
			immutable totalBefore = (prevDoc !is null && prevDoc.cachedNodeCount > 0) ? prevDoc.cachedNodeCount : parse.cst.nodeCount(store, root);
			immutable replacedBefore = parse.cst.nodeCount(store, anchor.anchorEntity);
			immutable materialized = parse.cst.materializeEventsCounted(store, state.events.items[0 .. state.events.count], anchor.startByte, options.storageMode);
			immutable newSubtree = materialized.root;
			if (newSubtree != ecrs.registry.invalidEntity) {
				immutable newCount = materialized.nodeCount;
				if (parse.cst.replaceSubtreeInStore(store, root, anchor, newSubtree, updatedSlice, hooks)) {
					parse.cst.clearDiagnostics(store, root);
					output.stats.reusedNodes = totalBefore > replacedBefore ? totalBefore - replacedBefore : 0;
					output.stats.reparsedNodes = newCount;
					output.stats.reparsedBytes = sliceText.length;
					output.stats.fellBackToFull = false;
					output.root = root;
					output.stepsExecuted = state.stepsExecuted;
					output.errorCount = 0;
					output.ok = true;
					assert(parse.cst.validateInvariants(store, root), "incrementally reparsed CST satisfies invariants");
					return output;
				}
				cast(void) parse.cst.removeSubtree(store, newSubtree);
			}
		}
	}

	output.stats.fellBackToFull = true;
	output.stats.reparsedBytes = updatedSlice.length;
	immutable oldRoot = root;
	immutable full = parseInto(grammar, store, updatedSlice, grammar.startRule, options);
	output.root = full.root;
	output.stepsExecuted = full.stepsExecuted;
	output.errorCount = full.errorCount;
	output.ok = full.ok;
	output.allocationFailed = full.allocationFailed;
	if (!full.allocationFailed && full.root != ecrs.registry.invalidEntity) {
		if (oldRoot != ecrs.registry.invalidEntity) {
			parse.cst.clearDiagnostics(store, oldRoot);
			cast(void) parse.cst.removeSubtree(store, oldRoot, hooks);
		}
		root = full.root;
		cast(void) parse.cst.notifySubtreeChanged(store, root, hooks);
		output.stats.reparsedNodes = parse.cst.nodeCount(store, root);
	}
	return output;
}

/// Computes the Levenshtein edit distance between `first` and `second`, capped early when exceeding `maxDistance`.
///
/// Params:
///   first = First byte sequence.
///   second = Second byte sequence.
///   maxDistance = Upper cutoff beyond which `maxDistance + 1` is returned.
///
/// Returns: Exact edit distance if `<= maxDistance`, otherwise `maxDistance + 1`.
///
/// Examples:
/// ---
/// assert(boundedEditDistance("exprot", "export", 2) == 2);
/// assert(boundedEditDistance("abc", "abcdef", 2) == 3);
/// ---
size_t boundedEditDistance(const(char)[] first, const(char)[] second, size_t maxDistance) {
	enum size_t maxWord = 64;
	if (first.length > maxWord || second.length > maxWord) return maxDistance + 1;
	immutable diff = first.length > second.length ? first.length - second.length : second.length - first.length;
	if (diff > maxDistance) return maxDistance + 1;

	size_t[maxWord + 1] previousRow;
	size_t[maxWord + 1] currentRow;
	foreach (j; 0 .. second.length + 1) previousRow[j] = j;
	foreach (i; 0 .. first.length) {
		currentRow[0] = i + 1;
		size_t rowMin = currentRow[0];
		foreach (j; 0 .. second.length) {
			immutable cost = first[i] == second[j] ? 0 : 1;
			immutable deletion = previousRow[j + 1] + 1;
			immutable insertion = currentRow[j] + 1;
			immutable substitution = previousRow[j] + cost;
			size_t best = deletion < insertion ? deletion : insertion;
			if (substitution < best) best = substitution;
			currentRow[j + 1] = best;
			if (best < rowMin) rowMin = best;
		}
		if (rowMin > maxDistance) return maxDistance + 1;
		foreach (j; 0 .. second.length + 1) previousRow[j] = currentRow[j];
	}
	return previousRow[second.length];
}


// --- package helpers ---------------------------------------------------------

/// Result of probing the base grammar without recovery (`captureBaseFailure`).
package(parse) struct BaseFailureResult {
	FailureContext failure; /// Furthest failure snapshot when `matched` is false.
	bool matched = false; /// True if the base grammar accepted the entire input cleanly.
}

/// Result of running a failure-only bytecode subprogram (`executeSubprogram`).
/// Release `events` with `scope(exit) fp.dynarray.free(result.events)`.
package(parse) struct SubprogramResult {
	size_t endOffset = 0; /// Exclusive byte offset reached when `matched` is true.
	fp.dynarray.DynamicArray!(parse.cst.ParseEvent) events; /// Parse events emitted during subprogram execution.
	MetaCapture[maxMetaCaptures] captures; /// Captured metavariable byte spans.
	bool matched = false; /// True if the subprogram halted cleanly.
}

/// Runs `grammar` on `source` with recovery disabled and returns whether it succeeded cleanly along with the furthest `FailureContext` on failure.
package(parse) BaseFailureResult captureBaseFailure(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source) @trusted {
	VmState state;
	scope(exit) freeVmState(state);
	ParseOptions probeOptions;
	probeOptions.repair = RepairPolicy.disabled;
	probeOptions.maxSteps = defaultMaxSteps;
	initVmState(state, &grammar, source, probeOptions, true);

	BaseFailureResult result;
	immutable matched = executeSingleRule(state, grammar.startRule);
	if (matched && state.offset == source.length && !state.allocationFailed) {
		result.matched = true;
		return result;
	}
	state.offset = state.furthestOffset;
	state.callStack.count = 0;
	result.failure = buildFailureContext(state);
	return result;
}

/// Executes an arbitrary bytecode entry point (such as a Tier-2 error production) at `startOffset`, returning matched offset, events, and metavariable captures.
package(parse) SubprogramResult executeSubprogram(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, uint entryPc, size_t startOffset) @trusted {
	VmState state;
	scope(exit) freeVmState(state);
	ParseOptions probeOptions;
	probeOptions.repair = RepairPolicy.disabled;
	probeOptions.maxSteps = defaultMaxSteps;
	initVmState(state, &grammar, source, probeOptions, true);
	state.offset = startOffset;
	state.instructionIndex = entryPc;

	SubprogramResult result;
	if (!runVmLoop(state)) return result;
	foreach (i; 0 .. state.events.count) {
		if (!fp.dynarray.pushBack(result.events, state.events.items[i])) {
			fp.dynarray.free(result.events);
			return SubprogramResult.init;
		}
	}
	result.endOffset = state.offset;
	result.captures = state.captures;
	result.matched = true;
	return result;
}


// --- helpers -----------------------------------------------------------------

private struct CallFrame {
	uint returnPc;
	parse.grammar.RuleId ruleId;
	uint startOffset;
	uint openEventIndex;
	parse.grammar.LabelId commitLabel;
	ushort recoverBase;
	ushort choiceBase;
	ushort savedSuppressDepth;
	ushort savedNotDepth;
	bool emittedOpen;
	bool committed;
}

private struct ChoiceFrame {
	uint failPc;
	uint savedOffset;
	uint savedEvents;
	parse.grammar.LabelId commitLabel;
	ushort savedCallDepth;
	ushort savedRecoverDepth;
	ushort savedSuppressDepth;
	ushort savedNotDepth;
	bool committed;
	ubyte paddingByte;
	ushort paddingShort;
	uint paddingWord;
}

private struct RecoverFrame {
	uint handlerPc;
	uint savedCallDepth;
	uint savedChoiceDepth;
	uint savedSuppressDepth;
	uint savedNotDepth;
	parse.grammar.LabelId label;
}

private struct FastStack(T) {
	fp.dynarray.DynamicArray!T backing;
	T* items = null;
	size_t count = 0;
	size_t capacity = 0;
}

private bool fastReserve(T)(ref FastStack!T stack, size_t needed) @trusted {
	if (needed <= stack.capacity) return true;
	if (fp.dynarray.reserve(stack.backing, needed) is null) return false;
	stack.items = stack.backing.ptr;
	stack.capacity = fp.dynarray.capacity(stack.backing);
	return true;
}

pragma(inline, false)
private T* fastAllocSlow(T)(ref FastStack!T stack) @trusted {
	immutable nextCapacity = stack.capacity == 0 ? 16 : stack.capacity * 2;
	if (!fastReserve(stack, nextCapacity)) return null;
	return &stack.items[stack.count++];
}

pragma(inline, true)
private T* fastAlloc(T)(ref FastStack!T stack) @trusted {
	if (stack.count < stack.capacity)
		return &stack.items[stack.count++];
	return fastAllocSlow(stack);
}

pragma(inline, false)
private bool fastPushSlow(T)(ref FastStack!T stack, T value) @trusted {
	immutable nextCapacity = stack.capacity == 0 ? 16 : stack.capacity * 2;
	if (!fastReserve(stack, nextCapacity)) return false;
	stack.items[stack.count++] = value;
	return true;
}

pragma(inline, true)
private bool fastPush(T)(ref FastStack!T stack, T value) @trusted {
	if (stack.count < stack.capacity) {
		stack.items[stack.count++] = value;
		return true;
	}
	return fastPushSlow(stack, value);
}

private void fastFree(T)(ref FastStack!T stack) @trusted {
	fp.dynarray.free(stack.backing);
	stack = FastStack!T.init;
}

private struct VmState {
	const(parse.grammar.CompiledGrammar)* grammar;
	const(parse.grammar.Instruction)[] codeSlice;
	const(parse.grammar.CompiledRule)[] rulesSlice;
	const(parse.grammar.CharClassSpan)[] classesSlice;
	const(parse.grammar.ByteSet)[] masksSlice;
	const(parse.grammar.FastTriviaSpec)[] fastTriviaSlice;
	const(fp.string.String)[] literalsSlice;
	const(char)[] source;
	ParseOptions options;
	uint instructionIndex;
	size_t offset;
	size_t stepsExecuted;
	size_t repairsDone;
	size_t furthestOffset;
	const(char)[] furthestExpected;
	size_t lastFailOffset = size_t.max;
	const(char)[] lastFailExpected;
	parse.grammar.LabelId activeLabel;
	parse.grammar.RuleId[maxRuleStackSuffix] furthestStack;
	ubyte furthestStackLen;
	uint suppressEventsDepth;
	uint notLookaheadDepth;
	FastStack!CallFrame callStack;
	FastStack!ChoiceFrame choiceStack;
	FastStack!RecoverFrame recoverStack;
	FastStack!(parse.cst.ParseEvent) events;
	fp.dynarray.DynamicArray!(parse.cst.DiagnosticInfo) diagnostics;
	MetaCapture[maxMetaCaptures] captures;
	bool inProbe;
	bool allocationFailed;
	bool tokenOpen;
	size_t tokenStartOffset;
	size_t tokenEventMark;
	parse.grammar.TokenKind activeTokenKind;
}

private void initVmState(ref VmState state, const(parse.grammar.CompiledGrammar)* grammar, const(char)[] source, ParseOptions options, bool inProbe) @trusted {
	static assert(CallFrame.sizeof == 32, "CallFrame is a compact 32-byte frame");
	static assert(ChoiceFrame.sizeof == 32, "ChoiceFrame is a compact 32-byte frame");
	state.grammar = grammar;
	state.codeSlice = fp.dynarray.slice(grammar.code);
	state.rulesSlice = fp.dynarray.slice(grammar.rules);
	state.classesSlice = fp.dynarray.slice(grammar.charClasses);
	state.masksSlice = fp.dynarray.slice(grammar.firstMasks);
	state.fastTriviaSlice = fp.dynarray.slice(grammar.fastTrivia);
	state.literalsSlice = fp.dynarray.slice(grammar.literals);
	state.source = source;
	state.options = options;
	state.inProbe = inProbe;
	state.activeLabel = parse.grammar.invalidLabel;
	state.activeTokenKind = parse.grammar.invalidToken;
	state.suppressEventsDepth = 0;
	state.notLookaheadDepth = 0;
	if (!inProbe && source.length >= 256) {
		cast(void) fastReserve(state.callStack, 64);
		cast(void) fastReserve(state.choiceStack, 64);
		cast(void) fastReserve(state.recoverStack, 16);
		cast(void) fastReserve(state.events, source.length / 2 + 64);
	}
}

private void freeVmState(ref VmState state) {
	fastFree(state.callStack);
	fastFree(state.choiceStack);
	fastFree(state.recoverStack);
	fastFree(state.events);
	fp.dynarray.free(state.diagnostics);
}

pragma(inline, true)
private bool pushDirectEvent(ref VmState state, uint startByte, uint endByte, parse.grammar.RuleId ruleId, parse.grammar.TokenKind tokenKind, parse.cst.EventKind kind, ubyte flags) @trusted {
	auto slot = fastAlloc(state.events);
	if (slot is null) {
		state.allocationFailed = true;
		return false;
	}
	slot.startByte = startByte;
	slot.endByte = endByte;
	slot.ruleId = ruleId;
	slot.tokenKind = tokenKind;
	slot.kind = kind;
	slot.flags = flags;
	return true;
}

pragma(inline, true)
private bool pushRawLeafEvent(ref VmState state, uint startByte, uint endByte) @trusted {
	immutable kind = rawLeafKind(state);
	immutable coalesceFloor = state.choiceStack.count > 0 ? state.choiceStack.items[state.choiceStack.count - 1].savedEvents : 0;
	if (state.events.count > coalesceFloor) {
		auto previous = &state.events.items[state.events.count - 1];
		if (previous.kind == kind && previous.ruleId == parse.grammar.invalidRule && previous.tokenKind == parse.grammar.invalidToken && previous.endByte == startByte) {
			previous.endByte = endByte;
			return true;
		}
	}
	return pushDirectEvent(state, startByte, endByte, parse.grammar.invalidRule, parse.grammar.invalidToken, kind, 0);
}

pragma(inline, true)
private bool pushEvent(ref VmState state, parse.cst.ParseEvent event) @trusted {
	if (state.suppressEventsDepth > 0) return true;
	// Never mutate an event behind an active backtrack mark, or rollback cannot undo its endByte.
	if (event.ruleId == parse.grammar.invalidRule && event.tokenKind == parse.grammar.invalidToken && (event.kind == parse.cst.EventKind.leafToken || event.kind == parse.cst.EventKind.leafTrivia)) {
		immutable coalesceFloor = state.choiceStack.count > 0 ? state.choiceStack.items[state.choiceStack.count - 1].savedEvents : 0;
		if (state.events.count > coalesceFloor) {
			auto previous = &state.events.items[state.events.count - 1];
			if (previous.kind == event.kind && previous.ruleId == parse.grammar.invalidRule && previous.tokenKind == parse.grammar.invalidToken && previous.endByte == event.startByte) {
				previous.endByte = event.endByte;
				return true;
			}
		}
	}
	return pushDirectEvent(state, event.startByte, event.endByte, event.ruleId, event.tokenKind, event.kind, event.flags);
}

pragma(inline, true)
private parse.cst.EventKind rawLeafKind(ref const VmState state) @trusted {
	if (state.callStack.count > 0) {
		immutable ruleId = state.callStack.items[state.callStack.count - 1].ruleId;
		if (state.rulesSlice.ptr[ruleId].role == parse.grammar.RuleRole.trivia)
			return parse.cst.EventKind.leafTrivia;
	}
	return parse.cst.EventKind.leafToken;
}

pragma(inline, true)
private void noteFailureAt(ref VmState state, size_t offset, const(char)[] expected) @trusted {
	if (state.notLookaheadDepth != 0) return;
	if (offset != state.lastFailOffset || expected.length > 0) {
		state.lastFailOffset = offset;
		state.lastFailExpected = expected;
	}
	if (offset >= state.furthestOffset) {
		state.offset = offset;
		recordFailureSite(state, expected);
	}
}

pragma(inline, false)
private void recordFailureSite(ref VmState state, const(char)[] expected) @trusted {
	if (state.offset != state.lastFailOffset || expected.length > 0) {
		state.lastFailOffset = state.offset;
		state.lastFailExpected = expected;
	}
	if (state.offset < state.furthestOffset) return;
	if (state.offset == state.furthestOffset && state.furthestExpected.length > 0 && expected.length == 0) return;
	state.furthestOffset = state.offset;
	state.furthestExpected = expected;
	immutable depth = state.callStack.count;
	immutable count = depth < maxRuleStackSuffix ? depth : maxRuleStackSuffix;
	state.furthestStackLen = cast(ubyte) count;
	foreach (i; 0 .. count)
		state.furthestStack[i] = state.callStack.items[depth - count + i].ruleId;
}

private bool executeSingleRule(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	state.instructionIndex = state.rulesSlice.ptr[ruleId].entryPc;
	if (!enterRule(state, ruleId, cast(uint) state.codeSlice.length)) return false;
	return runVmLoop(state);
}

private void runRuleWithRecovery(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	immutable matched = executeSingleRule(state, ruleId);
	if (state.allocationFailed) return;
	if (matched && state.offset == state.source.length) return;
	if (state.inProbe) return;

	// Attempt recovery at document level when the start rule failed or left unparsed input.
	if (fp.dynarray.size(state.diagnostics) == 0) {
		handleTopLevelFailure(state, ruleId);
	}
}

private bool finalizeTopLevelEvents(ref VmState state, parse.grammar.RuleId startRule) @trusted {
	state.suppressEventsDepth = 0;
	state.notLookaheadDepth = 0;
	if (state.offset == state.source.length && state.callStack.count == 0 && fp.dynarray.size(state.diagnostics) == 0 && state.events.count >= 2 && state.events.items[0].kind == parse.cst.EventKind.openNode && state.events.items[state.events.count - 1].kind == parse.cst.EventKind.closeNode)
		return true;
	immutable sourceLen = cast(uint) state.source.length;
	if (state.events.count == 0) {
		if (!pushEvent(state, parse.cst.ParseEvent(0, sourceLen, startRule, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0))) return false;
		if (sourceLen > 0) {
			if (!pushEvent(state, parse.cst.ParseEvent(0, sourceLen, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError))) return false;
		}
		return pushEvent(state, parse.cst.ParseEvent(0, sourceLen, startRule, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, sourceLen > 0 ? parse.cst.NodeFlag.hasError : 0));
	}
	// Flush any suppressed token or leaf-trivia frames above open nodes so consumed bytes stay lossless.
	while (state.callStack.count > 0 && !state.callStack.items[state.callStack.count - 1].emittedOpen) {
		immutable frame = state.callStack.items[--state.callStack.count];
		if (!closeUnwoundFrame(state, frame)) return false;
	}
	// Close any unclosed frames left by an aborted parse and cover any trailing bytes losslessly.
	if (state.offset < state.source.length) {
		if (!pushEvent(state, parse.cst.ParseEvent(cast(uint) state.offset, sourceLen, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError))) return false;
		state.offset = state.source.length;
	}
	while (state.callStack.count > 0) {
		immutable frame = state.callStack.items[--state.callStack.count];
		if (!closeUnwoundFrame(state, frame)) return false;
	}
	// Ensure root spans the full document when trailing bytes were appended after root closed.
	if (state.events.count >= 2 && state.events.items[0].kind == parse.cst.EventKind.openNode) {
		size_t depth = 0;
		size_t rootClose = fp.pointer.notFound;
		foreach (i; 0 .. state.events.count) {
			if (state.events.items[i].kind == parse.cst.EventKind.openNode) ++depth;
			else if (state.events.items[i].kind == parse.cst.EventKind.closeNode) {
				--depth;
				if (depth == 0) {
					rootClose = i;
					break;
				}
			}
		}
		if (rootClose != fp.pointer.notFound && rootClose + 1 < state.events.count) {
			parse.cst.ParseEvent updated = state.events.items[rootClose];
			foreach (i; rootClose + 1 .. state.events.count)
				state.events.items[i - 1] = state.events.items[i];
			updated.endByte = sourceLen;
			updated.flags |= parse.cst.NodeFlag.hasError;
			state.events.items[state.events.count - 1] = updated;
		}
	}
	return true;
}

pragma(inline, true)
private bool enterRule(ref VmState state, parse.grammar.RuleId ruleId, uint returnPc) @trusted {
	if (state.callStack.count >= maxCallDepth) return false;
	const rule = &state.rulesSlice.ptr[ruleId];
	immutable eventMark = cast(uint) state.events.count;
	immutable prevSuppress = state.suppressEventsDepth;
	bool emittedOpen = false;
	if (rule.role == parse.grammar.RuleRole.token || rule.isLeafTrivia) {
		++state.suppressEventsDepth;
	} else if (rule.role != parse.grammar.RuleRole.inlined && !rule.isPureTrivia && state.suppressEventsDepth == 0) {
		immutable nodeFlags = rule.delimiterKind != parse.grammar.DelimiterKind.none ? parse.cst.NodeFlag.delimited : parse.cst.NodeFlag.none;
		if (!pushDirectEvent(state, cast(uint) state.offset, cast(uint) state.offset, ruleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, nodeFlags))
			return false;
		emittedOpen = true;
	}

	auto frame = fastAlloc(state.callStack);
	if (frame is null) {
		state.suppressEventsDepth = prevSuppress;
		state.allocationFailed = true;
		return false;
	}
	frame.returnPc = returnPc;
	frame.ruleId = ruleId;
	frame.startOffset = cast(uint) state.offset;
	frame.openEventIndex = eventMark;
	frame.commitLabel = parse.grammar.invalidLabel;
	frame.recoverBase = cast(ushort) state.recoverStack.count;
	frame.choiceBase = cast(ushort) state.choiceStack.count;
	frame.savedSuppressDepth = cast(ushort) prevSuppress;
	frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
	frame.emittedOpen = emittedOpen;
	frame.committed = false;
	if (rule.recoveryPc != parse.grammar.noTarget && state.recoverStack.count < maxRecoverDepth) {
		if (!fastPush(state.recoverStack, RecoverFrame(rule.recoveryPc, cast(uint) state.callStack.count, cast(uint) state.choiceStack.count, state.suppressEventsDepth, state.notLookaheadDepth, rule.recoveryLabel))) {
			state.suppressEventsDepth = prevSuppress;
			state.allocationFailed = true;
			return false;
		}
	}
	return true;
}

pragma(inline, true)
private bool leaveRule(ref VmState state) @trusted {
	if (state.callStack.count == 0) return false;
	const frame = &state.callStack.items[--state.callStack.count];
	state.recoverStack.count = frame.recoverBase;
	state.suppressEventsDepth = frame.savedSuppressDepth;
	state.notLookaheadDepth = frame.savedNotDepth;

	const rule = &state.rulesSlice.ptr[frame.ruleId];
	if (rule.role == parse.grammar.RuleRole.token) {
		if (state.suppressEventsDepth == 0) {
			immutable eventKind = rule.actionKind != parse.grammar.ActionKind.none ? parse.cst.EventKind.entityToken : parse.cst.EventKind.leafToken;
			if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, eventKind, 0))
				return false;
		}
	} else if (rule.isLeafTrivia) {
		if (state.suppressEventsDepth == 0 && state.offset > frame.startOffset) {
			if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
				return false;
		}
	} else if (!frame.emittedOpen) {
		// Inlined, pure-trivia, or suppressed rule emits no wrapper CST node.
	} else if (rule.role == parse.grammar.RuleRole.trivia && !hasNestedRuleEvents(state, frame.openEventIndex + 1)) {
		state.events.count = frame.openEventIndex;
		if (state.offset > frame.startOffset) {
			if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
				return false;
		}
	} else {
		immutable nodeFlags = rule.delimiterKind != parse.grammar.DelimiterKind.none ? parse.cst.NodeFlag.delimited : parse.cst.NodeFlag.none;
		if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, nodeFlags))
			return false;
	}
	state.instructionIndex = frame.returnPc;
	return true;
}

private bool hasNestedRuleEvents(ref const VmState state, size_t startIndex) @trusted {
	foreach (i; startIndex .. state.events.count) {
		if (state.events.items[i].ruleId != parse.grammar.invalidRule) return true;
	}
	return false;
}

private enum StepStatus : ubyte {
	continued,
	failed,
	halted,
}

version (WebAssembly) {
	private bool runVmLoop(ref VmState state) @trusted {
		const codePtr = state.codeSlice.ptr;
		immutable codeSize = state.codeSlice.length;
		immutable maxSteps = state.options.maxSteps;
		size_t steps = state.stepsExecuted;
		while (state.instructionIndex < codeSize && !state.allocationFailed) {
			if (steps >= maxSteps) {
				state.stepsExecuted = steps;
				return false;
			}
			++steps;
			immutable status = stepInstruction(state, codePtr[state.instructionIndex]);
			if (status == StepStatus.halted) {
				state.stepsExecuted = steps;
				return true;
			}
			if (status == StepStatus.failed) {
				state.stepsExecuted = steps;
				if (!handleFailure(state)) return false;
				steps = state.stepsExecuted;
			}
		}
		state.stepsExecuted = steps;
		return !state.allocationFailed && state.callStack.count == 0;
	}
} else {
	private alias TailHandler = StepStatus function(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @nogc nothrow;

	private TailHandler[parse.grammar.OpCode.max + 1] buildTailHandlers() @safe {
		TailHandler[parse.grammar.OpCode.max + 1] table = &tailFallback;
		table[parse.grammar.OpCode.halt] = &tailHalt;
		table[parse.grammar.OpCode.matchLiteral] = &tailMatchLiteral;
		table[parse.grammar.OpCode.matchByte] = &tailMatchByte;
		table[parse.grammar.OpCode.matchTwoBytes] = &tailMatchTwoBytes;
		table[parse.grammar.OpCode.matchByteOrJump] = &tailMatchByteOrJump;
		table[parse.grammar.OpCode.matchTwoBytesOrJump] = &tailMatchTwoBytesOrJump;
		table[parse.grammar.OpCode.matchCharClass] = &tailMatchCharClass;
		table[parse.grammar.OpCode.matchCharClassOrJump] = &tailMatchCharClassOrJump;
		table[parse.grammar.OpCode.matchCharClassStar] = &tailMatchCharClassStar;
		table[parse.grammar.OpCode.matchCharClassPlus] = &tailMatchCharClassPlus;
		table[parse.grammar.OpCode.notCharClass] = &tailNotCharClass;
		table[parse.grammar.OpCode.notLiteral] = &tailNotLiteral;
		table[parse.grammar.OpCode.matchEof] = &tailMatchEof;
		table[parse.grammar.OpCode.scanUntilByte] = &tailScanUntilByte;
		table[parse.grammar.OpCode.scanUntilTwoBytes] = &tailScanUntilTwoBytes;
		table[parse.grammar.OpCode.skipTriviaFast] = &tailSkipTriviaFast;
		table[parse.grammar.OpCode.call] = &tailCall;
		table[parse.grammar.OpCode.ret] = &tailRet;
		table[parse.grammar.OpCode.choice] = &tailChoice;
		table[parse.grammar.OpCode.commit] = &tailCommit;
		table[parse.grammar.OpCode.partialCommit] = &tailPartialCommit;
		table[parse.grammar.OpCode.backCommit] = &tailBackCommit;
		table[parse.grammar.OpCode.failTwice] = &tailFailTwice;
		table[parse.grammar.OpCode.predict] = &tailPredict;
		table[parse.grammar.OpCode.jumpIfNotFirst] = &tailJumpIfNotFirst;
		table[parse.grammar.OpCode.jumpIfNotTwoBytes] = &tailJumpIfNotTwoBytes;
		table[parse.grammar.OpCode.jump] = &tailJump;
		return table;
	}

	private static immutable TailHandler[parse.grammar.OpCode.max + 1] tailHandlers = buildTailHandlers();

	pragma(inline, true)
	private StepStatus tailDispatch(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (steps >= burstLimit) {
			state.instructionIndex = codeIndex;
			state.offset = offset;
			state.stepsExecuted = steps;
			return StepStatus.continued;
		}
		return tailHandlers[codePtr[codeIndex].opcode](state, codePtr, codeIndex, offset, steps + 1, burstLimit);
	}

	pragma(inline, false)
	private StepStatus tailHandleFail(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (!state.allocationFailed && state.choiceStack.count > 0 && state.activeLabel == parse.grammar.invalidLabel) {
			const top = &state.choiceStack.items[state.choiceStack.count - 1];
			if (!top.committed && findCommittedCallAbove(*state, top.savedCallDepth) == fp.pointer.notFound) {
				--state.choiceStack.count;
				state.suppressEventsDepth = top.savedSuppressDepth;
				state.notLookaheadDepth = top.savedNotDepth;
				state.events.count = top.savedEvents;
				state.callStack.count = top.savedCallDepth;
				state.recoverStack.count = top.savedRecoverDepth;
				return tailDispatch(state, codePtr, top.failPc, top.savedOffset, steps, burstLimit);
			}
		}
		state.instructionIndex = codeIndex;
		state.offset = offset;
		state.stepsExecuted = steps;
		return StepStatus.failed;
	}

	private StepStatus tailHalt(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		cast(void) codePtr;
		cast(void) burstLimit;
		state.instructionIndex = codeIndex;
		state.offset = offset;
		state.stepsExecuted = steps;
		return StepStatus.halted;
	}

	// wrapper: tail-call dispatch table entry for OpCode.jump
	private StepStatus tailJump(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		return tailDispatch(state, codePtr, codePtr[codeIndex].operand, offset, steps, burstLimit);
	}

	private StepStatus tailJumpIfNotFirst(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		const mask = &state.masksSlice.ptr[instruction.aux];
		bool allowed = mask.matchesEof;
		if (offset < state.source.length) {
			immutable nextByte = cast(ubyte) state.source.ptr[offset];
			allowed = (mask.bits[nextByte >> 6] & (1UL << (nextByte & 63))) != 0;
		}
		return tailDispatch(state, codePtr, allowed ? codeIndex + 1 : instruction.operand, offset, steps, burstLimit);
	}

	private StepStatus tailJumpIfNotTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		immutable matched = offset + 2 <= state.source.length && state.source.ptr[offset] == firstByte && state.source.ptr[offset + 1] == secondByte;
		return tailDispatch(state, codePtr, matched ? codeIndex + 1 : instruction.operand, offset, steps, burstLimit);
	}

	private StepStatus tailPredict(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		const table = &state.grammar.predictTables[codePtr[codeIndex].operand];
		immutable target = offset < state.source.length ? table.targets[cast(ubyte) state.source.ptr[offset]] : table.eofTarget;
		if (target != parse.grammar.noTarget)
			return tailDispatch(state, codePtr, target, offset, steps, burstLimit);
		noteFailureAt(*state, offset, null);
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailMatchByte(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.source.length && state.source.ptr[offset] == cast(char) instruction.aux) {
			immutable nextOffset = offset + 1;
			if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailHandleFail(state, codePtr, codeIndex, nextOffset, steps, burstLimit);
			return tailDispatch(state, codePtr, codeIndex + 1, nextOffset, steps, burstLimit);
		}
		noteFailureAt(*state, offset, fp.string.slice(state.literalsSlice.ptr[instruction.operand]));
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailMatchTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		if (offset + 2 <= state.source.length && state.source.ptr[offset] == firstByte && state.source.ptr[offset + 1] == secondByte) {
			immutable nextOffset = offset + 2;
			if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailHandleFail(state, codePtr, codeIndex, nextOffset, steps, burstLimit);
			return tailDispatch(state, codePtr, codeIndex + 1, nextOffset, steps, burstLimit);
		}
		noteFailureAt(*state, offset, fp.string.slice(state.literalsSlice.ptr[instruction.operand]));
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailMatchByteOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.source.length && state.source.ptr[offset] == cast(char) instruction.aux) {
			immutable nextOffset = offset + 1;
			if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailHandleFail(state, codePtr, codeIndex, nextOffset, steps, burstLimit);
			return tailDispatch(state, codePtr, codeIndex + 1, nextOffset, steps, burstLimit);
		}
		return tailDispatch(state, codePtr, instruction.operand, offset, steps, burstLimit);
	}

	private StepStatus tailMatchTwoBytesOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		if (offset + 2 <= state.source.length && state.source.ptr[offset] == firstByte && state.source.ptr[offset + 1] == secondByte) {
			immutable nextOffset = offset + 2;
			if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailHandleFail(state, codePtr, codeIndex, nextOffset, steps, burstLimit);
			return tailDispatch(state, codePtr, codeIndex + 1, nextOffset, steps, burstLimit);
		}
		return tailDispatch(state, codePtr, instruction.operand, offset, steps, burstLimit);
	}

	private StepStatus tailMatchLiteral(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		const literal = fp.string.slice(state.literalsSlice.ptr[codePtr[codeIndex].operand]);
		if (fp.string.startsWith(state.source, literal, offset)) {
			immutable nextOffset = offset + literal.length;
			if (literal.length > 0 && state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailHandleFail(state, codePtr, codeIndex, nextOffset, steps, burstLimit);
			return tailDispatch(state, codePtr, codeIndex + 1, nextOffset, steps, burstLimit);
		}
		noteFailureAt(*state, offset, literal);
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailMatchCharClass(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.offset = offset;
		state.instructionIndex = codeIndex;
		if (execMatchCharClass(*state, codePtr[codeIndex].operand) == StepStatus.continued)
			return tailDispatch(state, codePtr, codeIndex + 1, state.offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
	}

	private StepStatus tailMatchCharClassOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		state.offset = offset;
		state.instructionIndex = codeIndex;
		if (execMatchCharClassOrJump(*state, instruction.aux, instruction.operand) == StepStatus.continued)
			return tailDispatch(state, codePtr, state.instructionIndex, state.offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
	}

	private StepStatus tailMatchCharClassStar(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.offset = offset;
		state.instructionIndex = codeIndex;
		if (execMatchCharClassLoop(*state, codePtr[codeIndex].operand, false) == StepStatus.continued)
			return tailDispatch(state, codePtr, codeIndex + 1, state.offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
	}

	private StepStatus tailMatchCharClassPlus(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.offset = offset;
		state.instructionIndex = codeIndex;
		if (execMatchCharClassLoop(*state, codePtr[codeIndex].operand, true) == StepStatus.continued)
			return tailDispatch(state, codePtr, codeIndex + 1, state.offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
	}

	private StepStatus tailNotCharClass(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.offset = offset;
		state.instructionIndex = codeIndex;
		if (execNotCharClass(*state, codePtr[codeIndex].operand) == StepStatus.continued)
			return tailDispatch(state, codePtr, codeIndex + 1, offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailNotLiteral(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		const literal = fp.string.slice(state.literalsSlice.ptr[codePtr[codeIndex].operand]);
		if (!fp.string.startsWith(state.source, literal, offset))
			return tailDispatch(state, codePtr, codeIndex + 1, offset, steps, burstLimit);
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailMatchEof(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (offset >= state.source.length)
			return tailDispatch(state, codePtr, codeIndex + 1, offset, steps, burstLimit);
		noteFailureAt(*state, offset, "end of input");
		return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
	}

	private StepStatus tailScanUntilByte(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable stopByte = cast(char) codePtr[codeIndex].operand;
		const sourcePtr = state.source.ptr;
		immutable sourceLen = state.source.length;
		size_t cursor = offset;
		while (cursor < sourceLen && sourcePtr[cursor] != stopByte)
			++cursor;
		if (cursor > offset && state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) cursor))
			return tailHandleFail(state, codePtr, codeIndex, cursor, steps, burstLimit);
		return tailDispatch(state, codePtr, codeIndex + 1, cursor, steps, burstLimit);
	}

	private StepStatus tailScanUntilTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable packed = codePtr[codeIndex].operand;
		immutable firstByte = cast(char)(packed & 0xFF);
		immutable secondByte = cast(char)((packed >> 8) & 0xFF);
		const sourcePtr = state.source.ptr;
		immutable sourceLen = state.source.length;
		size_t cursor = offset;
		while (cursor < sourceLen) {
			if (sourcePtr[cursor] == firstByte && cursor + 1 < sourceLen && sourcePtr[cursor + 1] == secondByte)
				break;
			++cursor;
		}
		if (cursor > offset && state.suppressEventsDepth == 0 && !pushRawLeafEvent(*state, cast(uint) offset, cast(uint) cursor))
			return tailHandleFail(state, codePtr, codeIndex, cursor, steps, burstLimit);
		return tailDispatch(state, codePtr, codeIndex + 1, cursor, steps, burstLimit);
	}

	private StepStatus tailSkipTriviaFast(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable specIndex = codePtr[codeIndex].operand;
		state.offset = offset;
		immutable outcome = tryScanFastTrivia(*state, specIndex);
		if (outcome == FastTriviaOutcome.done)
			return tailDispatch(state, codePtr, codeIndex + 1, state.offset, steps, burstLimit);
		if (outcome == FastTriviaOutcome.fallback) {
			immutable ruleId = state.fastTriviaSlice.ptr[specIndex].ruleId;
			if (!enterRule(*state, ruleId, codeIndex + 1))
				return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
			return tailDispatch(state, codePtr, state.rulesSlice.ptr[ruleId].entryPc, state.offset, steps, burstLimit);
		}
		return tailHandleFail(state, codePtr, codeIndex, state.offset, steps, burstLimit);
	}

	private StepStatus tailCall(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable ruleId = codePtr[codeIndex].operand;
		state.offset = offset;
		if (!enterRule(*state, ruleId, codeIndex + 1))
			return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
		return tailDispatch(state, codePtr, state.rulesSlice.ptr[ruleId].entryPc, offset, steps, burstLimit);
	}

	private StepStatus tailRet(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.offset = offset;
		if (!leaveRule(*state)) {
			state.instructionIndex = codeIndex;
			state.stepsExecuted = steps;
			return StepStatus.halted;
		}
		immutable returnPc = state.instructionIndex;
		if (state.callStack.count == 0 && returnPc >= state.codeSlice.length) {
			state.stepsExecuted = steps;
			return StepStatus.halted;
		}
		return tailDispatch(state, codePtr, returnPc, offset, steps, burstLimit);
	}

	private StepStatus tailChoice(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (state.choiceStack.count >= maxChoiceDepth)
			return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
		auto frame = fastAlloc(state.choiceStack);
		if (frame is null) {
			state.allocationFailed = true;
			return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
		}
		frame.failPc = instruction.operand;
		frame.savedOffset = cast(uint) offset;
		frame.savedEvents = cast(uint) state.events.count;
		frame.commitLabel = parse.grammar.invalidLabel;
		frame.savedCallDepth = cast(ushort) state.callStack.count;
		frame.savedRecoverDepth = cast(ushort) state.recoverStack.count;
		frame.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
		frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		frame.committed = false;
		if (instruction.flags != 0) ++state.notLookaheadDepth;
		return tailDispatch(state, codePtr, codeIndex + 1, offset, steps, burstLimit);
	}

	private StepStatus tailCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (state.choiceStack.count > 0) --state.choiceStack.count;
		return tailDispatch(state, codePtr, codePtr[codeIndex].operand, offset, steps, burstLimit);
	}

	private StepStatus tailPartialCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (state.choiceStack.count == 0)
			return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
		auto top = &state.choiceStack.items[state.choiceStack.count - 1];
		if (offset == top.savedOffset) {
			immutable exitPc = top.failPc;
			--state.choiceStack.count;
			return tailDispatch(state, codePtr, exitPc, offset, steps, burstLimit);
		}
		top.savedOffset = cast(uint) offset;
		top.savedEvents = cast(uint) state.events.count;
		top.savedCallDepth = cast(ushort) state.callStack.count;
		top.savedRecoverDepth = cast(ushort) state.recoverStack.count;
		top.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
		top.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		return tailDispatch(state, codePtr, codePtr[codeIndex].operand, offset, steps, burstLimit);
	}

	private StepStatus tailBackCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		if (state.choiceStack.count == 0)
			return tailHandleFail(state, codePtr, codeIndex, offset, steps, burstLimit);
		const top = &state.choiceStack.items[--state.choiceStack.count];
		state.suppressEventsDepth = top.savedSuppressDepth;
		state.notLookaheadDepth = top.savedNotDepth;
		state.events.count = top.savedEvents;
		state.callStack.count = top.savedCallDepth;
		state.recoverStack.count = top.savedRecoverDepth;
		return tailDispatch(state, codePtr, codePtr[codeIndex].operand, top.savedOffset, steps, burstLimit);
	}

	private StepStatus tailFailTwice(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		size_t failOffset = offset;
		if (state.choiceStack.count > 0) {
			const top = &state.choiceStack.items[--state.choiceStack.count];
			failOffset = top.savedOffset;
			state.suppressEventsDepth = top.savedSuppressDepth;
			state.notLookaheadDepth = top.savedNotDepth;
			state.events.count = top.savedEvents;
			state.callStack.count = top.savedCallDepth;
			state.recoverStack.count = top.savedRecoverDepth;
		}
		return tailHandleFail(state, codePtr, codeIndex, failOffset, steps, burstLimit);
	}

	private StepStatus tailFallback(VmState* state, const(parse.grammar.Instruction)* codePtr, uint codeIndex, size_t offset, size_t steps, size_t burstLimit) @trusted {
		state.instructionIndex = codeIndex;
		state.offset = offset;
		state.stepsExecuted = steps;
		immutable status = stepInstruction(*state, codePtr[codeIndex]);
		if (status == StepStatus.continued && !state.allocationFailed && state.instructionIndex < state.codeSlice.length)
			return tailDispatch(state, codePtr, state.instructionIndex, state.offset, steps, burstLimit);
		return status;
	}

	private bool runVmLoop(ref VmState state) @trusted {
		const codePtr = state.codeSlice.ptr;
		immutable codeSize = state.codeSlice.length;
		immutable maxSteps = state.options.maxSteps;
		version (assert) enum size_t burstSize = 128;
		else enum size_t burstSize = 16_384;

		while (state.instructionIndex < codeSize && !state.allocationFailed) {
			if (state.stepsExecuted >= maxSteps) return false;
			immutable remaining = maxSteps - state.stepsExecuted;
			immutable burstLimit = state.stepsExecuted + (remaining < burstSize ? remaining : burstSize);
			immutable status = tailDispatch(&state, codePtr, state.instructionIndex, state.offset, state.stepsExecuted, burstLimit);
			if (status == StepStatus.halted) return true;
			if (status == StepStatus.failed) {
				if (!handleFailure(state)) return false;
			}
		}
		return !state.allocationFailed && state.callStack.count == 0;
	}
}

pragma(inline, true)
private StepStatus stepInstruction(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.halt:
			return StepStatus.halted;
		case parse.grammar.OpCode.matchLiteral:
			return execMatchLiteral(state, instruction.operand);
		case parse.grammar.OpCode.matchByte:
			return execMatchByte(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTwoBytes:
			return execMatchTwoBytes(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchByteOrJump:
			return execMatchByteOrJump(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTwoBytesOrJump:
			return execMatchTwoBytesOrJump(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchCharClass:
			return execMatchCharClass(state, instruction.operand);
		case parse.grammar.OpCode.matchCharClassOrJump:
			return execMatchCharClassOrJump(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchCharClassStar:
			return execMatchCharClassLoop(state, instruction.operand, false);
		case parse.grammar.OpCode.matchCharClassPlus:
			return execMatchCharClassLoop(state, instruction.operand, true);
		case parse.grammar.OpCode.skipTriviaFast:
			return execSkipTriviaFast(state, instruction.operand);
		case parse.grammar.OpCode.call:
			if (!enterRule(state, instruction.operand, state.instructionIndex + 1)) return StepStatus.failed;
			state.instructionIndex = state.rulesSlice.ptr[instruction.operand].entryPc;
			return StepStatus.continued;
		case parse.grammar.OpCode.ret:
			if (!leaveRule(state)) return StepStatus.halted;
			immutable finished = state.callStack.count == 0 && state.instructionIndex >= state.codeSlice.length;
			return finished ? StepStatus.halted : StepStatus.continued;
		case parse.grammar.OpCode.jump:
			state.instructionIndex = instruction.operand;
			return StepStatus.continued;
		case parse.grammar.OpCode.jumpIfNotFirst:
			return execJumpIfNotFirst(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.jumpIfNotTwoBytes:
			return execJumpIfNotTwoBytes(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.predict:
			return execPredict(state, instruction.operand);
		default:
			return stepExtendedInstruction(state, instruction);
	}
}

pragma(inline, true)
private StepStatus stepExtendedInstruction(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.notCharClass:
			return execNotCharClass(state, instruction.operand);
		case parse.grammar.OpCode.notLiteral:
			return execNotLiteral(state, instruction.operand);
		case parse.grammar.OpCode.matchEof:
			return execMatchEof(state);
		case parse.grammar.OpCode.scanUntilByte:
			return execScanUntilByte(state, cast(char) instruction.operand);
		case parse.grammar.OpCode.scanUntilTwoBytes:
			return execScanUntilTwoBytes(state, instruction.operand);
		case parse.grammar.OpCode.matchAny:
			return execMatchAny(state);
		case parse.grammar.OpCode.pratt:
			return execPratt(state, instruction.operand);
		case parse.grammar.OpCode.lexicalHook:
			return execLexicalHook(state, instruction.operand);
		default:
			return stepControlInstruction(state, instruction);
	}
}

private StepStatus execTokenOrCapture(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.openToken:
			state.tokenOpen = true;
			state.tokenStartOffset = state.offset;
			state.tokenEventMark = state.events.count;
			state.activeTokenKind = cast(parse.grammar.TokenKind) instruction.operand;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.closeToken:
			if (state.tokenOpen) {
				state.events.count = state.tokenEventMark;
				cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) state.tokenStartOffset, cast(uint) state.offset, parse.grammar.invalidRule, state.activeTokenKind, parse.cst.EventKind.leafToken, 0));
				state.tokenOpen = false;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.syncToFollow:
			execSyncToFollow(state, instruction.operand);
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.captureMetaStart:
			if (instruction.operand < maxMetaCaptures) {
				state.captures[instruction.operand].startByte = state.offset;
				state.captures[instruction.operand].valid = false;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.captureMetaEnd:
			if (instruction.operand < maxMetaCaptures) {
				state.captures[instruction.operand].endByte = state.offset;
				state.captures[instruction.operand].valid = true;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		default:
			return StepStatus.failed;
	}
}

pragma(inline, true)
private StepStatus stepControlInstruction(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.choice:
			return execChoice(state, instruction.operand, instruction.flags != 0);
		case parse.grammar.OpCode.commit:
			if (state.choiceStack.count > 0) --state.choiceStack.count;
			state.instructionIndex = instruction.operand;
			return StepStatus.continued;
		case parse.grammar.OpCode.partialCommit:
			return execPartialCommit(state, instruction.operand);
		case parse.grammar.OpCode.backCommit:
			return execBackCommit(state, instruction.operand);
		case parse.grammar.OpCode.failTwice:
			if (state.choiceStack.count > 0) {
				const top = &state.choiceStack.items[--state.choiceStack.count];
				state.offset = top.savedOffset;
				state.suppressEventsDepth = top.savedSuppressDepth;
				state.notLookaheadDepth = top.savedNotDepth;
				state.events.count = top.savedEvents;
				state.callStack.count = top.savedCallDepth;
				state.recoverStack.count = top.savedRecoverDepth;
			}
			return StepStatus.failed;
		case parse.grammar.OpCode.cut:
			execCut(state, instruction.operand);
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.throwLabel:
			state.activeLabel = instruction.operand;
			if (instruction.flags == 0 && state.callStack.count > 0) {
				state.callStack.items[state.callStack.count - 1].committed = true;
				state.callStack.items[state.callStack.count - 1].commitLabel = instruction.operand;
			}
			return StepStatus.failed;
		case parse.grammar.OpCode.pushRecover:
			if (state.recoverStack.count >= maxRecoverDepth) return StepStatus.failed;
			immutable recLabel = instruction.aux == ushort.max ? parse.grammar.invalidLabel : cast(parse.grammar.LabelId) instruction.aux;
			if (!fastPush(state.recoverStack, RecoverFrame(instruction.operand, cast(uint) state.callStack.count, cast(uint) state.choiceStack.count, state.suppressEventsDepth, state.notLookaheadDepth, recLabel))) {
				state.allocationFailed = true;
				return StepStatus.failed;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.popRecover:
			if (state.recoverStack.count > 0) --state.recoverStack.count;
			++state.instructionIndex;
			return StepStatus.continued;
		default:
			return execTokenOrCapture(state, instruction);
	}
}

pragma(inline, true)
private StepStatus execJumpIfNotFirst(ref VmState state, uint maskIndex, uint skipTarget) @trusted {
	const mask = &state.masksSlice.ptr[maskIndex];
	bool allowed = mask.matchesEof;
	if (state.offset < state.source.length) {
		immutable nextByte = cast(ubyte) state.source.ptr[state.offset];
		allowed = (mask.bits[nextByte >> 6] & (1UL << (nextByte & 63))) != 0;
	}
	if (!allowed) {
		state.instructionIndex = skipTarget;
		return StepStatus.continued;
	}
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execJumpIfNotTwoBytes(ref VmState state, uint packedBytes, uint skipTarget) @trusted {
	immutable firstByte = cast(char)(packedBytes & 0xFF);
	immutable secondByte = cast(char)((packedBytes >> 8) & 0xFF);
	if (state.offset + 2 <= state.source.length && state.source.ptr[state.offset] == firstByte && state.source.ptr[state.offset + 1] == secondByte) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	state.instructionIndex = skipTarget;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchByteOrJump(ref VmState state, char expectedByte, uint skipTarget) @trusted {
	if (state.offset < state.source.length && state.source.ptr[state.offset] == expectedByte) {
		immutable start = cast(uint) state.offset;
		++state.offset;
		if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	state.instructionIndex = skipTarget;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchTwoBytesOrJump(ref VmState state, ushort packedBytes, uint skipTarget) @trusted {
	immutable firstByte = cast(char)(packedBytes & 0xFF);
	immutable secondByte = cast(char)(packedBytes >> 8);
	if (state.offset + 2 <= state.source.length && state.source.ptr[state.offset] == firstByte && state.source.ptr[state.offset + 1] == secondByte) {
		immutable start = cast(uint) state.offset;
		state.offset += 2;
		if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	state.instructionIndex = skipTarget;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchCharClassOrJump(ref VmState state, ushort classIndex, uint skipTarget) @trusted {
	if (state.offset >= state.source.length) {
		state.instructionIndex = skipTarget;
		return StepStatus.continued;
	}
	const span = &state.classesSlice.ptr[classIndex];
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	size_t next = state.offset;
	if (lead < 128) {
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0) {
			state.instructionIndex = skipTarget;
			return StepStatus.continued;
		}
		next = state.offset + 1;
	} else {
		immutable decoded = fp.string.utf.decode(state.source, next);
		if (!decoded.valid || !matchesNonAsciiCharClass(state, span, decoded.codepoint)) {
			state.instructionIndex = skipTarget;
			return StepStatus.continued;
		}
	}
	immutable start = cast(uint) state.offset;
	state.offset = next;
	if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) next))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execNotCharClass(ref VmState state, uint classIndex) @trusted {
	if (state.offset >= state.source.length) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	const span = &state.classesSlice.ptr[classIndex];
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	if (lead < 128) {
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) != 0)
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	size_t next = state.offset;
	immutable decoded = fp.string.utf.decode(state.source, next);
	if (decoded.valid && matchesNonAsciiCharClass(state, span, decoded.codepoint))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execNotLiteral(ref VmState state, uint literalIndex) @trusted {
	const literal = fp.string.slice(state.literalsSlice.ptr[literalIndex]);
	if (fp.string.startsWith(state.source, literal, state.offset))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchEof(ref VmState state) @trusted {
	if (state.offset >= state.source.length) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, "end of input");
	return StepStatus.failed;
}

pragma(inline, true)
private StepStatus execScanUntilByte(ref VmState state, char stopByte) @trusted {
	const sourcePtr = state.source.ptr;
	immutable sourceLen = state.source.length;
	immutable start = cast(uint) state.offset;
	size_t cursor = start;
	while (cursor < sourceLen && sourcePtr[cursor] != stopByte)
		++cursor;
	state.offset = cursor;
	if (cursor > start && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) cursor))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execScanUntilTwoBytes(ref VmState state, uint packedBytes) @trusted {
	immutable firstByte = cast(char)(packedBytes & 0xFF);
	immutable secondByte = cast(char)((packedBytes >> 8) & 0xFF);
	const sourcePtr = state.source.ptr;
	immutable sourceLen = state.source.length;
	immutable start = cast(uint) state.offset;
	size_t cursor = start;
	while (cursor < sourceLen) {
		if (sourcePtr[cursor] == firstByte && cursor + 1 < sourceLen && sourcePtr[cursor + 1] == secondByte)
			break;
		++cursor;
	}
	state.offset = cursor;
	if (cursor > start && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) cursor))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchByte(ref VmState state, char expectedByte, uint literalIndex) @trusted {
	if (state.offset < state.source.length && state.source.ptr[state.offset] == expectedByte) {
		immutable start = cast(uint) state.offset;
		++state.offset;
		if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, fp.string.slice(state.literalsSlice.ptr[literalIndex]));
	return StepStatus.failed;
}

pragma(inline, true)
private StepStatus execMatchTwoBytes(ref VmState state, uint packedBytes, uint literalIndex) @trusted {
	immutable firstByte = cast(char)(packedBytes & 0xFF);
	immutable secondByte = cast(char)((packedBytes >> 8) & 0xFF);
	if (state.offset + 2 <= state.source.length && state.source.ptr[state.offset] == firstByte && state.source.ptr[state.offset + 1] == secondByte) {
		immutable start = cast(uint) state.offset;
		state.offset += 2;
		if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, fp.string.slice(state.literalsSlice.ptr[literalIndex]));
	return StepStatus.failed;
}

private enum FastTriviaOutcome : ubyte {
	done,
	fallback,
	failed,
}

pragma(inline, true)
private FastTriviaOutcome tryScanFastTrivia(ref VmState state, uint specIndex) @trusted {
	const spec = &state.fastTriviaSlice.ptr[specIndex];
	immutable ws0 = spec.wsAsciiBits[0];
	immutable ws1 = spec.wsAsciiBits[1];
	immutable bail0 = spec.bailoutAsciiBits[0];
	immutable bail1 = spec.bailoutAsciiBits[1];
	const sourcePtr = state.source.ptr;
	immutable sourceLen = state.source.length;
	immutable start = state.offset;
	size_t cursor = start;
	immutable highMask = ws1 | bail1;
	while (cursor < sourceLen) {
		immutable byteValue = cast(ubyte) sourcePtr[cursor];
		if (byteValue < 64) {
			immutable bit = 1UL << byteValue;
			if ((ws0 & bit) != 0) {
				++cursor;
				continue;
			}
			if ((bail0 & bit) != 0)
				return FastTriviaOutcome.fallback;
			break;
		}
		if (byteValue < 128) {
			if (highMask == 0) break;
			immutable bit = 1UL << (byteValue - 64);
			if ((ws1 & bit) != 0) {
				++cursor;
				continue;
			}
			if ((bail1 & bit) != 0)
				return FastTriviaOutcome.fallback;
			break;
		}
		if (spec.bailOnNonAscii)
			return FastTriviaOutcome.fallback;
		break;
	}
	if (cursor > start) {
		state.offset = cursor;
		if (state.suppressEventsDepth == 0) {
			if (!pushDirectEvent(state, cast(uint) start, cast(uint) cursor, spec.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
				return FastTriviaOutcome.failed;
		}
	}
	return FastTriviaOutcome.done;
}

pragma(inline, true)
private StepStatus execSkipTriviaFast(ref VmState state, uint specIndex) @trusted {
	immutable outcome = tryScanFastTrivia(state, specIndex);
	if (outcome == FastTriviaOutcome.failed) return StepStatus.failed;
	if (outcome == FastTriviaOutcome.fallback) {
		immutable ruleId = state.fastTriviaSlice.ptr[specIndex].ruleId;
		if (!enterRule(state, ruleId, state.instructionIndex + 1)) return StepStatus.failed;
		state.instructionIndex = state.rulesSlice.ptr[ruleId].entryPc;
		return StepStatus.continued;
	}
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchLiteral(ref VmState state, uint literalIndex) @trusted {
	const literal = fp.string.slice(state.literalsSlice.ptr[literalIndex]);
	immutable litLen = literal.length;
	bool matched = false;
	if (litLen == 1) {
		matched = state.offset < state.source.length && state.source.ptr[state.offset] == literal.ptr[0];
	} else {
		matched = fp.string.startsWith(state.source, literal, state.offset);
	}
	if (matched) {
		immutable start = cast(uint) state.offset;
		state.offset += litLen;
		if (litLen > 0 && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, literal);
	return StepStatus.failed;
}

pragma(inline, true)
private bool matchesNonAsciiCharClass(ref const VmState state, const(parse.grammar.CharClassSpan)* span, uint codepoint) @trusted {
	bool inside = false;
	if ((span.unicodePosMask | span.unicodeNegMask) != 0) {
		immutable props = fp.string.unicode.propertiesOf(codepoint);
		inside = (props & span.unicodePosMask) != 0 || (cast(ushort)(~props) & span.unicodeNegMask) != 0;
	}
	if (!inside && span.count > 0) {
		const ranges = fp.dynarray.slice(state.grammar.charRanges)[span.start .. span.start + span.count];
		inside = fp.string.utf.inRanges(ranges, codepoint);
	}
	return span.negation == parse.grammar.NegationMode.positive ? inside : !inside;
}

pragma(inline, true)
private StepStatus execMatchCharClass(ref VmState state, uint classIndex) @trusted {
	if (state.offset >= state.source.length) {
		noteFailureAt(state, state.offset, "character");
		return StepStatus.failed;
	}
	const span = &state.classesSlice.ptr[classIndex];
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	size_t next = state.offset;
	if (lead < 128) {
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0) {
			noteFailureAt(state, state.offset, "character");
			return StepStatus.failed;
		}
		next = state.offset + 1;
	} else {
		immutable decoded = fp.string.utf.decode(state.source, next);
		if (!decoded.valid) {
			noteFailureAt(state, state.offset, "valid UTF-8 character");
			return StepStatus.failed;
		}
		if (!matchesNonAsciiCharClass(state, span, decoded.codepoint)) {
			noteFailureAt(state, state.offset, "character");
			return StepStatus.failed;
		}
	}
	immutable start = cast(uint) state.offset;
	state.offset = next;
	if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) next))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private StepStatus execMatchCharClassLoop(ref VmState state, uint classIndex, bool requireOne) @trusted {
	const span = &state.classesSlice.ptr[classIndex];
	immutable bits0 = span.asciiBits[0];
	immutable bits1 = span.asciiBits[1];
	const source = state.source;
	const sourcePtr = source.ptr;
	immutable sourceLen = source.length;
	immutable start = state.offset;
	size_t cursor = start;
	while (cursor < sourceLen) {
		immutable lead = cast(ubyte) sourcePtr[cursor];
		if (lead < 128) {
			immutable word = lead < 64 ? bits0 : bits1;
			if ((word & (1UL << (lead & 63))) == 0) break;
			++cursor;
			continue;
		}
		size_t next = cursor;
		immutable decoded = fp.string.utf.decode(source, next);
		if (!decoded.valid) break;
		if (!matchesNonAsciiCharClass(state, span, decoded.codepoint)) break;
		cursor = next;
	}
	if (requireOne && cursor == start) {
		noteFailureAt(state, state.offset, "character");
		return StepStatus.failed;
	}
	state.offset = cursor;
	if (cursor > start && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, cast(uint) start, cast(uint) cursor))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchAny(ref VmState state) @trusted {
	if (state.offset >= state.source.length) {
		noteFailureAt(state, state.offset, "any character");
		return StepStatus.failed;
	}
	size_t next = state.offset;
	if (cast(ubyte) state.source.ptr[state.offset] < 128) {
		next = state.offset + 1;
	} else {
		immutable decoded = fp.string.utf.decode(state.source, next);
		if (!decoded.valid) next = state.offset + 1;
	}
	immutable start = cast(uint) state.offset;
	state.offset = next;
	if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) next))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execPredict(ref VmState state, uint tableIndex) @trusted {
	const table = &state.grammar.predictTables[tableIndex];
	uint target = parse.grammar.noTarget;
	if (state.offset < state.source.length) target = table.targets[cast(ubyte) state.source.ptr[state.offset]];
	else target = table.eofTarget;
	if (target == parse.grammar.noTarget) {
		noteFailureAt(state, state.offset, null);
		return StepStatus.failed;
	}
	state.instructionIndex = target;
	return StepStatus.continued;
}

private StepStatus execLexicalHook(ref VmState state, uint hookIndex) @trusted {
	const hook = &state.grammar.hooks[hookIndex];
	immutable matched = hook.callback(state.source, state.offset, cast(void*) hook.userData);
	if (!matched.matched || matched.endOffset < state.offset || matched.endOffset > state.source.length) {
		noteFailureAt(state, state.offset, fp.string.slice(hook.name));
		return StepStatus.failed;
	}
	immutable tokenKind = matched.tokenKind != parse.grammar.invalidToken ? matched.tokenKind : hook.tokenKind;
	immutable start = state.offset;
	state.offset = matched.endOffset;
	if (!pushEvent(state, parse.cst.ParseEvent(cast(uint) start, cast(uint) state.offset, parse.grammar.invalidRule, tokenKind, parse.cst.EventKind.leafToken, 0)))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execChoice(ref VmState state, uint failPc, bool isNegative) @trusted {
	if (state.choiceStack.count >= maxChoiceDepth) return StepStatus.failed;
	auto frame = fastAlloc(state.choiceStack);
	if (frame is null) {
		state.allocationFailed = true;
		return StepStatus.failed;
	}
	frame.failPc = failPc;
	frame.savedOffset = cast(uint) state.offset;
	frame.savedEvents = cast(uint) state.events.count;
	frame.commitLabel = parse.grammar.invalidLabel;
	frame.savedCallDepth = cast(ushort) state.callStack.count;
	frame.savedRecoverDepth = cast(ushort) state.recoverStack.count;
	frame.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
	frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
	frame.committed = false;
	if (isNegative) ++state.notLookaheadDepth;
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execPartialCommit(ref VmState state, uint loopPc) @trusted {
	if (state.choiceStack.count == 0) return StepStatus.failed;
	auto top = &state.choiceStack.items[state.choiceStack.count - 1];
	// Guard against zero-width repetition loops consuming zero bytes.
	if (state.offset == top.savedOffset) {
		immutable exitPc = top.failPc;
		--state.choiceStack.count;
		state.instructionIndex = exitPc;
		return StepStatus.continued;
	}
	top.savedOffset = cast(uint) state.offset;
	top.savedEvents = cast(uint) state.events.count;
	top.savedCallDepth = cast(ushort) state.callStack.count;
	top.savedRecoverDepth = cast(ushort) state.recoverStack.count;
	top.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
	top.savedNotDepth = cast(ushort) state.notLookaheadDepth;
	state.instructionIndex = loopPc;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execBackCommit(ref VmState state, uint targetPc) @trusted {
	if (state.choiceStack.count == 0) return StepStatus.failed;
	const top = &state.choiceStack.items[--state.choiceStack.count];
	state.offset = top.savedOffset;
	state.suppressEventsDepth = top.savedSuppressDepth;
	state.notLookaheadDepth = top.savedNotDepth;
	state.events.count = top.savedEvents;
	state.callStack.count = top.savedCallDepth;
	state.recoverStack.count = top.savedRecoverDepth;
	state.instructionIndex = targetPc;
	return StepStatus.continued;
}

private void execCut(ref VmState state, parse.grammar.LabelId label) @trusted {
	if (state.callStack.count > 0) {
		auto callTop = &state.callStack.items[state.callStack.count - 1];
		callTop.committed = true;
		if (label != parse.grammar.invalidLabel) callTop.commitLabel = label;
		if (state.choiceStack.count > callTop.choiceBase) {
			auto choiceTop = &state.choiceStack.items[state.choiceStack.count - 1];
			choiceTop.committed = true;
			choiceTop.commitLabel = label;
		}
	} else if (state.choiceStack.count > 0) {
		auto choiceTop = &state.choiceStack.items[state.choiceStack.count - 1];
		choiceTop.committed = true;
		choiceTop.commitLabel = label;
	}
}


// --- helpers: built-in Pratt precedence climbing -----------------------------

private StepStatus execPratt(ref VmState state, uint prattIndex) @trusted {
	if (!parsePrattExpr(state, prattIndex, 0, 0)) return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private bool runNestedRule(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	immutable savedPc = state.instructionIndex;
	immutable baseCallDepth = state.callStack.count;
	immutable baseChoiceDepth = state.choiceStack.count;
	immutable baseRecoverDepth = state.recoverStack.count;
	immutable savedOffset = state.offset;
	immutable savedEvents = state.events.count;
	immutable savedSuppress = state.suppressEventsDepth;
	const codePtr = state.codeSlice.ptr;
	immutable sentinel = cast(uint) state.codeSlice.length;

	if (!enterRule(state, ruleId, sentinel)) return false;
	state.instructionIndex = state.rulesSlice.ptr[ruleId].entryPc;
	while (state.instructionIndex < sentinel && !state.allocationFailed) {
		if (state.stepsExecuted >= state.options.maxSteps) break;
		++state.stepsExecuted;
		immutable status = stepInstruction(state, codePtr[state.instructionIndex]);
		if (status == StepStatus.halted) break;
		if (status == StepStatus.failed) {
			if (!backtrackWithin(state, baseChoiceDepth)) {
				state.offset = savedOffset;
				state.suppressEventsDepth = savedSuppress;
				state.events.count = savedEvents;
				state.callStack.count = baseCallDepth;
				state.choiceStack.count = baseChoiceDepth;
				state.recoverStack.count = baseRecoverDepth;
				state.instructionIndex = savedPc;
				return false;
			}
		}
	}
	immutable ok = !state.allocationFailed && state.callStack.count == baseCallDepth;
	state.instructionIndex = savedPc;
	if (!ok) {
		state.offset = savedOffset;
		state.suppressEventsDepth = savedSuppress;
		state.events.count = savedEvents;
		state.callStack.count = baseCallDepth;
		state.choiceStack.count = baseChoiceDepth;
		state.recoverStack.count = baseRecoverDepth;
	}
	return ok;
}

private bool runNestedPc(ref VmState state, uint entryPc) @trusted {
	immutable savedPc = state.instructionIndex;
	immutable baseCallDepth = state.callStack.count;
	immutable baseChoiceDepth = state.choiceStack.count;
	immutable savedOffset = state.offset;
	immutable savedEvents = state.events.count;
	immutable savedSuppress = state.suppressEventsDepth;
	const codePtr = state.codeSlice.ptr;
	immutable sentinel = cast(uint) state.codeSlice.length;

	state.instructionIndex = entryPc;
	while (state.instructionIndex < sentinel && !state.allocationFailed) {
		if (state.stepsExecuted >= state.options.maxSteps) break;
		++state.stepsExecuted;
		immutable instruction = codePtr[state.instructionIndex];
		if (instruction.opcode == parse.grammar.OpCode.ret && state.callStack.count == baseCallDepth) {
			state.instructionIndex = savedPc;
			return true;
		}
		immutable status = stepInstruction(state, instruction);
		if (status == StepStatus.halted) break;
		if (status == StepStatus.failed) {
			if (!backtrackWithin(state, baseChoiceDepth)) {
				state.offset = savedOffset;
				state.suppressEventsDepth = savedSuppress;
				state.events.count = savedEvents;
				state.callStack.count = baseCallDepth;
				state.choiceStack.count = baseChoiceDepth;
				state.instructionIndex = savedPc;
				return false;
			}
		}
	}
	state.offset = savedOffset;
	state.suppressEventsDepth = savedSuppress;
	state.events.count = savedEvents;
	state.callStack.count = baseCallDepth;
	state.choiceStack.count = baseChoiceDepth;
	state.instructionIndex = savedPc;
	return false;
}

pragma(inline, true)
private bool backtrackWithin(ref VmState state, size_t floorDepth) @trusted {
	if (state.choiceStack.count <= floorDepth) return false;
	immutable top = state.choiceStack.items[--state.choiceStack.count];
	if (top.committed) return false;
	state.offset = top.savedOffset;
	state.suppressEventsDepth = top.savedSuppressDepth;
	state.events.count = top.savedEvents;
	state.callStack.count = top.savedCallDepth;
	state.recoverStack.count = top.savedRecoverDepth;
	state.instructionIndex = top.failPc;
	return true;
}

private void skipPrattTrivia(ref VmState state, parse.grammar.RuleId triviaRule) @trusted {
	if (triviaRule == parse.grammar.invalidRule) return;
	immutable fastIndex = state.rulesSlice.ptr[triviaRule].fastTriviaIndex;
	if (fastIndex != parse.grammar.noTarget && tryScanFastTrivia(state, fastIndex) != FastTriviaOutcome.fallback)
		return;
	cast(void) runNestedRule(state, triviaRule);
}

private bool matchPrattOperator(ref VmState state, ref const parse.grammar.PrattOperator entry) @trusted {
	if (entry.literalIndex != uint.max) {
		const literal = fp.string.slice(state.literalsSlice.ptr[entry.literalIndex]);
		if (literal.length == 1) {
			if (state.offset >= state.source.length || state.source.ptr[state.offset] != literal.ptr[0]) return false;
		} else if (!fp.string.startsWith(state.source, literal, state.offset)) {
			return false;
		}
		if (entry.boundary == parse.grammar.WordBoundaryMode.requireBoundary && state.offset + literal.length < state.source.length) {
			immutable after = state.source.ptr[state.offset + literal.length];
			if (fp.string.ascii.isLetter(after) || fp.string.ascii.isDigit(after) || after == '_') return false;
		}
		immutable start = state.offset;
		state.offset += literal.length;
		return pushEvent(state, parse.cst.ParseEvent(cast(uint) start, cast(uint) state.offset, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafToken, 0));
	}
	if (entry.operatorPc != parse.grammar.noTarget)
		return runNestedPc(state, entry.operatorPc);
	return false;
}

private bool insertEventAt(ref VmState state, size_t index, parse.cst.ParseEvent event) @trusted {
	if (!fastPush(state.events, event)) {
		state.allocationFailed = true;
		return false;
	}
	immutable count = state.events.count;
	foreach_reverse (i; index + 1 .. count)
		state.events.items[i] = state.events.items[i - 1];
	state.events.items[index] = event;
	return true;
}

private size_t matchPrattContinuation(ref VmState state, ref const parse.grammar.PrattSpec spec) @trusted {
	foreach (i; 0 .. spec.operatorCount) {
		const entry = &state.grammar.prattOperators[spec.operatorStart + i];
		if (entry.kind == parse.grammar.OperatorKind.prefix) continue;
		immutable opMarkOffset = state.offset;
		immutable opMarkEvents = state.events.count;
		if (matchPrattOperator(state, *entry)) return spec.operatorStart + i;
		state.offset = opMarkOffset;
		state.events.count = opMarkEvents;
	}
	return fp.pointer.notFound;
}

// bounded: depth is capped at `maxCallDepth`
private bool parsePrattExpr(ref VmState state, uint prattIndex, ubyte minPower, size_t depth) @trusted {
	if (depth >= maxCallDepth) return false;
	const spec = state.grammar.prattSpecs[prattIndex];
	immutable exprStart = state.offset;
	immutable eventStart = state.events.count;

	bool parsedLeft = false;
	foreach (i; 0 .. spec.operatorCount) {
		const entry = &state.grammar.prattOperators[spec.operatorStart + i];
		if (entry.kind != parse.grammar.OperatorKind.prefix) continue;
		immutable opMarkOffset = state.offset;
		immutable opMarkEvents = state.events.count;
		if (!matchPrattOperator(state, *entry)) {
			state.offset = opMarkOffset;
			state.events.count = opMarkEvents;
			continue;
		}
		skipPrattTrivia(state, spec.triviaRule);
		if (!parsePrattExpr(state, prattIndex, entry.rightPower, depth + 1)) {
			state.offset = exprStart;
			state.events.count = eventStart;
			return false;
		}
		if (!insertEventAt(state, eventStart, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, entry.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0))) return false;
		if (!pushEvent(state, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, entry.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0))) return false;
		parsedLeft = true;
		break;
	}
	if (!parsedLeft) {
		if (!runNestedRule(state, spec.atomRule)) return false;
	}

	bool lastWasNonAssoc = false;
	ubyte lastNonAssocPower = 0;
	while (!state.allocationFailed) {
		immutable beforeTriviaOffset = state.offset;
		immutable beforeTriviaEvents = state.events.count;
		skipPrattTrivia(state, spec.triviaRule);

		immutable chosen = matchPrattContinuation(state, spec);
		if (chosen == fp.pointer.notFound || state.grammar.prattOperators[chosen].leftPower < minPower) {
			state.offset = beforeTriviaOffset;
			state.events.count = beforeTriviaEvents;
			break;
		}
		const chosenOp = &state.grammar.prattOperators[chosen];
		if (lastWasNonAssoc && chosenOp.kind == parse.grammar.OperatorKind.infixNonAssoc && chosenOp.leftPower == lastNonAssocPower) {
			recordFailureSite(state, "parentheses around non-associative operator");
			state.offset = exprStart;
			state.events.count = eventStart;
			return false;
		}
		if (chosenOp.kind != parse.grammar.OperatorKind.postfix) {
			skipPrattTrivia(state, spec.triviaRule);
			if (!parsePrattExpr(state, prattIndex, chosenOp.rightPower, depth + 1)) {
				state.offset = beforeTriviaOffset;
				state.events.count = beforeTriviaEvents;
				break;
			}
		}
		if (!insertEventAt(state, eventStart, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, chosenOp.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0))) return false;
		if (!pushEvent(state, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, chosenOp.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0))) return false;
		lastWasNonAssoc = chosenOp.kind == parse.grammar.OperatorKind.infixNonAssoc;
		lastNonAssocPower = chosenOp.leftPower;
	}
	return !state.allocationFailed;
}


// --- helpers: failure handling, recovery, and bounded typo repair ------------

private FailureContext buildFailureContext(ref const VmState state) @trusted {
	FailureContext context;
	context.failureOffset = state.offset;
	if (state.lastFailOffset == state.offset)
		context.expectedText = state.lastFailExpected;
	else if (state.furthestOffset == state.offset)
		context.expectedText = state.furthestExpected;
	else
		context.expectedText = null;
	context.label = state.activeLabel;
	if (state.callStack.count > 0) {
		const top = &state.callStack.items[state.callStack.count - 1];
		context.ruleStartOffset = top.startOffset;
		if (context.label == parse.grammar.invalidLabel) {
			immutable committedIdx = findCommittedCallAbove(state, 0);
			if (committedIdx != fp.pointer.notFound)
				context.label = state.callStack.items[committedIdx].commitLabel;
		}
	}
	immutable tokEnd = scanTokenEnd(state.source, state.offset);
	context.unexpectedEndOffset = tokEnd;
	context.unexpectedText = state.source[state.offset .. tokEnd];
	immutable depth = state.callStack.count;
	if (depth > 0) {
		immutable count = depth < maxRuleStackSuffix ? depth : maxRuleStackSuffix;
		context.ruleStackLength = cast(ubyte) count;
		foreach (i; 0 .. count)
			context.ruleStack[i] = state.callStack.items[depth - count + i].ruleId;
	} else {
		context.ruleStackLength = state.furthestStackLen;
		foreach (i; 0 .. state.furthestStackLen)
			context.ruleStack[i] = state.furthestStack[i];
	}
	return context;
}

private size_t scanTokenEnd(const(char)[] source, size_t start) {
	if (start >= source.length) return start;
	immutable first = source[start];
	if (fp.string.ascii.isLetter(first) || first == '_') {
		size_t cursor = start + 1;
		while (cursor < source.length && (fp.string.ascii.isLetter(source[cursor]) || fp.string.ascii.isDigit(source[cursor]) || source[cursor] == '_'))
			++cursor;
		return cursor;
	}
	if (fp.string.ascii.isDigit(first)) {
		size_t cursor = start + 1;
		while (cursor < source.length && (fp.string.ascii.isDigit(source[cursor]) || source[cursor] == '.'))
			++cursor;
		return cursor;
	}
	size_t next = start;
	immutable decoded = fp.string.utf.decode(source, next);
	return decoded.valid ? next : start + 1;
}

pragma(inline, true)
private size_t findCommittedCallAbove(ref const VmState state, size_t floorDepth) @trusted {
	for (size_t i = state.callStack.count; i > floorDepth; --i)
		if (state.callStack.items[i - 1].committed) return i - 1;
	return fp.pointer.notFound;
}

pragma(inline, false)
private bool handleCommittedFailure(ref VmState state) @trusted {
	if (state.inProbe) return false;
	immutable hasChoice = state.choiceStack.count > 0;
	immutable committedChoice = hasChoice && state.choiceStack.items[state.choiceStack.count - 1].committed;
	immutable floorDepth = hasChoice ? state.choiceStack.items[state.choiceStack.count - 1].savedCallDepth : 0;
	immutable committedCallIndex = findCommittedCallAbove(state, floorDepth);
	immutable committedCall = committedCallIndex != fp.pointer.notFound;
	immutable isLabeled = state.activeLabel != parse.grammar.invalidLabel;
	if (!committedChoice && !committedCall && !isLabeled) return false;
	if (state.activeLabel == parse.grammar.invalidLabel && committedCall) {
		immutable committedLabel = state.callStack.items[committedCallIndex].commitLabel;
		if (committedLabel != parse.grammar.invalidLabel) state.activeLabel = committedLabel;
	}

	// Committed or labeled failure: try Tier-2 error production, bounded typo repair, then explicit recover handler, then panic sync!
	if (tryAdvisorErrorProduction(state)) return true;
	if (state.options.repair == RepairPolicy.enabled && tryBoundedTypoRepair(state)) return true;
	if (unwindToRecoverHandler(state)) return true;
	if (recoverCommittedRule(state)) return true;
	return false;
}

pragma(inline, true)
private bool handleFailure(ref VmState state) @trusted {
	if (state.allocationFailed) return false;
	if (state.choiceStack.count > 0 && state.activeLabel == parse.grammar.invalidLabel) {
		const top = &state.choiceStack.items[state.choiceStack.count - 1];
		if (!top.committed && findCommittedCallAbove(state, top.savedCallDepth) == fp.pointer.notFound) {
			--state.choiceStack.count;
			state.offset = top.savedOffset;
			state.suppressEventsDepth = top.savedSuppressDepth;
			state.notLookaheadDepth = top.savedNotDepth;
			state.events.count = top.savedEvents;
			state.callStack.count = top.savedCallDepth;
			state.recoverStack.count = top.savedRecoverDepth;
			state.instructionIndex = top.failPc;
			return true;
		}
	}
	return handleCommittedFailure(state);
}

private bool tryAdvisorErrorProduction(ref VmState state) @trusted {
	if (state.options.advisor.tryErrorProduction is null) return false;
	const context = buildFailureContext(state);
	fp.dynarray.DynamicArray!(parse.cst.ParseEvent) prodEvents;
	scope(exit) fp.dynarray.free(prodEvents);
	auto match = state.options.advisor.tryErrorProduction(state.options.advisor.userData, *state.grammar, state.source, context, prodEvents);
	if (!match.matched) return false;

	if (state.callStack.count > 0) {
		immutable frame = state.callStack.items[--state.callStack.count];
		state.events.count = frame.openEventIndex + 1;
		state.choiceStack.count = frame.choiceBase;
		state.recoverStack.count = frame.recoverBase;
		foreach (i; 0 .. fp.dynarray.size(prodEvents))
			cast(void) fastPush(state.events, prodEvents[i]);
		state.offset = match.endOffset;
		recordDiagnostic(state, match.diagnostic);
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
		state.activeLabel = parse.grammar.invalidLabel;
		state.lastFailOffset = size_t.max;
		state.lastFailExpected = null;
		state.instructionIndex = frame.returnPc;
		return true;
	}
	fp.lifecycle.endLifetime(match.diagnostic);
	return false;
}

private bool tryBoundedTypoRepair(ref VmState state) @trusted {
	if (state.repairsDone >= maxRepairAttempts) return false;
	if (state.instructionIndex >= state.codeSlice.length) return false;
	immutable instruction = state.codeSlice.ptr[state.instructionIndex];
	const(char)[] expected;
	if (instruction.opcode == parse.grammar.OpCode.matchLiteral || instruction.opcode == parse.grammar.OpCode.matchByte || instruction.opcode == parse.grammar.OpCode.matchTwoBytes)
		expected = fp.string.slice(state.literalsSlice.ptr[instruction.operand]);
	else
		return false;
	if (expected.length == 0) return false;
	const replacementText = expected;

	// Probe 1: Single-token insertion (emit Missing node and verify continuation advances).
	if (probeContinuation(state, state.instructionIndex + 1, state.offset)) {
		++state.repairsDone;
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) state.offset, cast(uint) state.offset, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafMissing, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
		recordRepairDiagnostic(state, state.offset, state.offset, expected, "missing expected token", replacementText);
		state.activeLabel = parse.grammar.invalidLabel;
		state.lastFailOffset = size_t.max;
		state.lastFailExpected = null;
		++state.instructionIndex;
		return true;
	}

	// Probe 2: Single-token typo substitution (bounded edit distance <= 2) or single-token deletion.
	immutable tokEnd = scanTokenEnd(state.source, state.offset);
	if (tokEnd > state.offset) {
		const got = state.source[state.offset .. tokEnd];
		if (boundedEditDistance(got, expected, 2) <= 2 && probeContinuation(state, state.instructionIndex + 1, tokEnd)) {
			++state.repairsDone;
			cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) state.offset, cast(uint) tokEnd, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
			recordRepairDiagnostic(state, state.offset, tokEnd, expected, "unexpected token; likely typo", replacementText);
			state.offset = tokEnd;
			state.activeLabel = parse.grammar.invalidLabel;
			state.lastFailOffset = size_t.max;
			state.lastFailExpected = null;
			++state.instructionIndex;
			return true;
		}
		if (probeContinuation(state, state.instructionIndex, tokEnd)) {
			++state.repairsDone;
			cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) state.offset, cast(uint) tokEnd, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
			recordRepairDiagnostic(state, state.offset, tokEnd, expected, "unexpected extra token", "");
			state.offset = tokEnd;
			state.activeLabel = parse.grammar.invalidLabel;
			state.lastFailOffset = size_t.max;
			state.lastFailExpected = null;
			return true;
		}
	}
	return false;
}

private bool probeContinuation(ref const VmState state, uint startPc, size_t startOffset) @trusted {
	VmState probe;
	scope(exit) freeVmState(probe);
	ParseOptions probeOptions;
	probeOptions.maxSteps = maxRepairProbeSteps;
	probeOptions.repair = RepairPolicy.disabled;
	initVmState(probe, state.grammar, state.source, probeOptions, true);
	probe.instructionIndex = startPc;
	probe.offset = startOffset;
	foreach (i; 0 .. state.callStack.count)
		if (!fastPush(probe.callStack, state.callStack.items[i])) return false;
	foreach (i; 0 .. state.choiceStack.count)
		if (!fastPush(probe.choiceStack, state.choiceStack.items[i])) return false;

	immutable sentinel = cast(uint) state.codeSlice.length;
	while (probe.instructionIndex < sentinel && probe.stepsExecuted < maxRepairProbeSteps && !probe.allocationFailed) {
		++probe.stepsExecuted;
		immutable status = stepInstruction(probe, state.codeSlice.ptr[probe.instructionIndex]);
		if (status == StepStatus.halted) return true;
		if (status == StepStatus.failed) {
			if (!handleFailure(probe)) return false;
		}
		if (probe.offset > startOffset) return true;
	}
	return probe.offset > startOffset || probe.instructionIndex >= sentinel;
}

private bool closeUnwoundFrame(ref VmState state, ref const CallFrame frame) @trusted {
	state.suppressEventsDepth = frame.savedSuppressDepth;
	if (frame.emittedOpen)
		return pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	const rule = &state.rulesSlice.ptr[frame.ruleId];
	if ((rule.role == parse.grammar.RuleRole.token || rule.isLeafTrivia) && frame.savedSuppressDepth == 0 && state.offset > frame.startOffset)
		return pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	return true;
}

private bool unwindToRecoverHandler(ref VmState state) @trusted {
	while (state.recoverStack.count > 0) {
		immutable handler = state.recoverStack.items[--state.recoverStack.count];
		immutable labelMatches = handler.label == parse.grammar.invalidLabel || handler.label == state.activeLabel;
		if (!labelMatches) continue;

		recordStandardFailureDiagnostic(state);
		// Close inner call frames above handler's call depth, keeping partial CST nodes and suppressed leaf bytes lossless.
		while (state.callStack.count > handler.savedCallDepth) {
			immutable frame = state.callStack.items[--state.callStack.count];
			cast(void) closeUnwoundFrame(state, frame);
		}
		state.suppressEventsDepth = handler.savedSuppressDepth;
		state.notLookaheadDepth = handler.savedNotDepth;
		state.choiceStack.count = handler.savedChoiceDepth;
		state.activeLabel = parse.grammar.invalidLabel;
		state.lastFailOffset = size_t.max;
		state.lastFailExpected = null;
		state.instructionIndex = handler.handlerPc;
		return true;
	}
	return false;
}

private bool recoverCommittedRule(ref VmState state) @trusted {
	if (state.callStack.count == 0) return false;
	recordStandardFailureDiagnostic(state);
	immutable committedIdx = findCommittedCallAbove(state, 0);
	immutable targetIdx = committedIdx != fp.pointer.notFound ? committedIdx : state.callStack.count - 1;
	while (state.callStack.count > targetIdx + 1) {
		immutable inner = state.callStack.items[--state.callStack.count];
		cast(void) closeUnwoundFrame(state, inner);
	}
	immutable frame = state.callStack.items[--state.callStack.count];
	state.suppressEventsDepth = frame.savedSuppressDepth;
	state.notLookaheadDepth = frame.savedNotDepth;
	state.choiceStack.count = frame.choiceBase;
	state.recoverStack.count = frame.recoverBase;

	const rule = &state.rulesSlice.ptr[frame.ruleId];
	if (!frame.emittedOpen && (rule.role == parse.grammar.RuleRole.token || rule.isLeafTrivia) && frame.savedSuppressDepth == 0 && state.offset > frame.startOffset)
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	execSyncToFollow(state, frame.ruleId);
	if (frame.emittedOpen)
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	state.activeLabel = parse.grammar.invalidLabel;
	state.lastFailOffset = size_t.max;
	state.lastFailExpected = null;
	state.instructionIndex = frame.returnPc;
	return true;
}

private void execSyncToFollow(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	immutable start = state.offset;
	const follow = state.rulesSlice.ptr[ruleId].followSet;
	while (state.offset < state.source.length) {
		immutable next = cast(ubyte) state.source.ptr[state.offset];
		if (parse.grammar.byteSetContains(follow, next) || next == '}' || next == ')' || next == ']' || next == ';' || next == '\n')
			break;
		++state.offset;
	}
	if (state.offset > start) {
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) start, cast(uint) state.offset, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	} else {
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) start, cast(uint) start, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafMissing, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	}
}

private bool applyTopLevelErrorProduction(ref VmState state, parse.grammar.RuleId startRule, ref fp.dynarray.DynamicArray!CallFrame savedCalls, size_t attemptOffset, bool resetFrame) @trusted {
	auto context = buildFailureContext(state);
	context.ruleStartOffset = attemptOffset;
	fp.dynarray.DynamicArray!(parse.cst.ParseEvent) prodEvents;
	scope(exit) fp.dynarray.free(prodEvents);
	auto match = state.options.advisor.tryErrorProduction(state.options.advisor.userData, *state.grammar, state.source, context, prodEvents);
	if (!match.matched) return false;

	foreach (i; 0 .. fp.dynarray.size(savedCalls))
		cast(void) fastPush(state.callStack, savedCalls[i]);
	if (resetFrame && state.callStack.count > 0)
		state.events.count = state.callStack.items[state.callStack.count - 1].openEventIndex + 1;
	recordDiagnostic(state, match.diagnostic);
	immutable hadEvents = state.events.count > 0;
	immutable sourceLen = cast(uint) state.source.length;
	if (!hadEvents)
		cast(void) pushEvent(state, parse.cst.ParseEvent(0, sourceLen, startRule, parse.grammar.invalidToken, parse.cst.EventKind.openNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	foreach (i; 0 .. fp.dynarray.size(prodEvents))
		cast(void) fastPush(state.events, prodEvents[i]);
	state.offset = match.endOffset;
	if (!hadEvents) {
		if (state.offset < state.source.length)
			cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) state.offset, sourceLen, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError));
		cast(void) pushEvent(state, parse.cst.ParseEvent(0, sourceLen, startRule, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
		state.offset = state.source.length;
	}
	return true;
}

private void handleTopLevelFailure(ref VmState state, parse.grammar.RuleId startRule) @trusted {
	immutable savedOffset = state.offset;
	state.offset = state.furthestOffset;
	fp.dynarray.DynamicArray!CallFrame savedCalls;
	scope(exit) fp.dynarray.free(savedCalls);
	foreach (i; 0 .. state.callStack.count)
		cast(void) fp.dynarray.pushBack(savedCalls, state.callStack.items[i]);
	state.callStack.count = 0;
	if (state.options.advisor.tryErrorProduction !is null) {
		if (applyTopLevelErrorProduction(state, startRule, savedCalls, savedOffset, false)) return;
		if (fp.dynarray.size(savedCalls) > 0 && fp.dynarray.back(savedCalls).startOffset < savedOffset) {
			if (applyTopLevelErrorProduction(state, startRule, savedCalls, fp.dynarray.back(savedCalls).startOffset, true)) return;
		}
	}
	recordStandardFailureDiagnostic(state);
	foreach (i; 0 .. fp.dynarray.size(savedCalls))
		cast(void) fastPush(state.callStack, savedCalls[i]);
	state.offset = savedOffset;
}

private void recordDiagnostic(ref VmState state, parse.cst.DiagnosticInfo info) @trusted {
	if (fp.dynarray.size(state.diagnostics) >= maxDiagnosticsPerParse) {
		fp.lifecycle.endLifetime(info);
		return;
	}
	if (!fp.dynarray.pushBack(state.diagnostics, info)) state.allocationFailed = true;
}

private void recordRepairDiagnostic(ref VmState state, size_t startByte, size_t endByte, const(char)[] expected, const(char)[] headline, const(char)[] replacement) @trusted {
	parse.cst.DiagnosticInfo info;
	info.startByte = startByte;
	info.endByte = endByte;
	info.severity = parse.cst.DiagnosticSeverity.error;
	info.failureLabel = state.activeLabel;
	std.typecons.Nullable!(fp.string.String) codeStr;
	codeStr = fp.string.clone("P001");
	if (!codeStr.isNull) info.code = codeStr.get;
	fp.string.String message;
	if (fp.string.append(message, headline, " `", expected, "`")) info.message = message;
	else fp.string.free(message);
	std.typecons.Nullable!(fp.string.String) expectedStr;
	expectedStr = fp.string.clone(expected);
	if (!expectedStr.isNull) info.expected = expectedStr.get;

	parse.cst.QuickFix fix;
	fix.preferred = true;
	fp.string.String title;
	if (replacement.length == 0) {
		if (fp.string.append(title, "Remove unexpected token")) fix.title = title;
		else fp.string.free(title);
	} else if (startByte == endByte) {
		if (fp.string.append(title, "Insert `", replacement, "`")) fix.title = title;
		else fp.string.free(title);
	} else {
		if (fp.string.append(title, "Replace with `", replacement, "`")) fix.title = title;
		else fp.string.free(title);
	}
	parse.cst.TextEdit edit;
	edit.startByte = startByte;
	edit.endByte = endByte;
	std.typecons.Nullable!(fp.string.String) replStr;
	replStr = fp.string.clone(replacement);
	if (!replStr.isNull) edit.replacement = replStr.get;
	cast(void) fp.dynarray.pushBack(fix.edits, edit);
	cast(void) fp.dynarray.pushBack(info.fixes, fix);

	if (state.options.advisor.matchFingerprint !is null) {
		const context = buildFailureContext(state);
		cast(void) state.options.advisor.matchFingerprint(state.options.advisor.userData, state.source, context, info);
	}
	recordDiagnostic(state, info);
}

private void recordStandardFailureDiagnostic(ref VmState state) @trusted {
	const context = buildFailureContext(state);
	parse.cst.DiagnosticInfo info;
	info.startByte = context.failureOffset;
	info.endByte = context.unexpectedEndOffset;
	info.severity = parse.cst.DiagnosticSeverity.error;
	info.failureLabel = context.label;
	std.typecons.Nullable!(fp.string.String) codeStr;
	codeStr = fp.string.clone("P000");
	if (!codeStr.isNull) info.code = codeStr.get;
	fp.string.String message;
	if (context.expectedText.length > 0) {
		if (fp.string.append(message, "expected `", context.expectedText, "`")) info.message = message;
		else fp.string.free(message);
		std.typecons.Nullable!(fp.string.String) expectedStr;
		expectedStr = fp.string.clone(context.expectedText);
		if (!expectedStr.isNull) info.expected = expectedStr.get;
	} else {
		if (fp.string.append(message, "syntax error")) info.message = message;
		else fp.string.free(message);
	}
	if (state.options.advisor.matchFingerprint !is null)
		cast(void) state.options.advisor.matchFingerprint(state.options.advisor.userData, state.source, context, info);
	recordDiagnostic(state, info);
}

private bool attachCollectedDiagnostics(ref ecrs.context.Context store, ecrs.registry.EntityId root, ref fp.dynarray.DynamicArray!(parse.cst.DiagnosticInfo) diagnostics) @trusted {
	foreach (i; 0 .. fp.dynarray.size(diagnostics)) {
		parse.cst.DiagnosticInfo moved;
		fp.lifecycle.moveInto(moved, diagnostics[i]);
		immutable target = parse.cst.nodeAtOffset(store, root, moved.startByte);
		if (parse.cst.addDiagnosticEntity(store, root, moved, target) == ecrs.registry.invalidEntity)
			return false;
	}
	return true;
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import fp.testing;
	static import parse.peg;
}

@system unittest {
	// Cut/commit, labeled failure recovery, and bounded typo repair preserve partial CST nodes and produce lossless trees.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string peg = "prog <- stmt* !.\nstmt <- 'let' ^missing_semi ident '=' num ';'~missing_semi('')\n@token\nident <- [a-z]+\n@token\nnum <- [0-9]+\n";
	auto loaded = parse.peg.parsePegInto(grammar, peg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "grammar compiles");

	// Clean input succeeds with zero errors and lossless round-trip.
	auto clean = parseDocument(compiled, "letx=1;lety=2;");
	scope(exit) free(clean);
	assert(clean.ok, "valid program parses cleanly");
	auto printedClean = parse.cst.printLossless(clean.tree.store, clean.tree.root);
	assert(!printedClean.isNull, "clean CST prints");
	scope(exit) fp.string.free(printedClean.get);
	assert(fp.string.equal(printedClean.get, "letx=1;lety=2;"), "clean CST round-trips verbatim");

	// Missing semicolon is automatically repaired by single-token insertion, preserving both statements!
	auto missingSemi = parseDocument(compiled, "letx=1lety=2;");
	scope(exit) free(missingSemi);
	assert(!missingSemi.ok, "missing semicolon reports an error");
	assert(missingSemi.errorCount == 1, "exactly one repair diagnostic emitted");
	auto printedFixed = parse.cst.printLossless(missingSemi.tree.store, missingSemi.tree.root);
	assert(!printedFixed.isNull, "recovered CST prints");
	scope(exit) fp.string.free(printedFixed.get);
	assert(fp.string.equal(printedFixed.get, "letx=1lety=2;"), "recovered CST stays 100% lossless");
	const diagnostics = parse.cst.diagnosticsOf(missingSemi.tree.store, missingSemi.tree.root);
	assert(diagnostics.length == 1, "diagnostic stored in ECRS");
	const info = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(missingSemi.tree.store, diagnostics[0]);
	assert(fp.dynarray.size(info.fixes) == 1, "automatic typo repair attached a quick-fix");
	assert(fp.string.equal(info.fixes[0].edits[0].replacement, ";"), "quick-fix inserts missing semicolon");
}

@system unittest {
	// Built-in Pratt precedence climbing builds properly nested operator trees with trivia preserved verbatim.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	immutable exprRule = parse.grammar.addRule(grammar, "expr");
	immutable numRule = parse.grammar.addRule(grammar, "num");
	immutable wsRule = parse.grammar.addRule(grammar, "ws");
	immutable addRule = parse.grammar.addRule(grammar, "add");
	immutable mulRule = parse.grammar.addRule(grammar, "mul");
	immutable negRule = parse.grammar.addRule(grammar, "neg");

	static immutable uint[2][1] digits = [['0', '9']];
	static immutable uint[2][1] spaces = [[' ', ' ']];
	parse.grammar.setRuleBody(grammar, numRule, parse.grammar.exprOneOrMore(grammar, parse.grammar.exprCharClass(grammar, digits[])));
	parse.grammar.setRuleRole(grammar, numRule, parse.grammar.RuleRole.token);
	parse.grammar.setRuleBody(grammar, wsRule, parse.grammar.exprZeroOrMore(grammar, parse.grammar.exprCharClass(grammar, spaces[])));
	parse.grammar.setRuleRole(grammar, wsRule, parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleBody(grammar, addRule, parse.grammar.exprEmpty(grammar));
	parse.grammar.setRuleBody(grammar, mulRule, parse.grammar.exprEmpty(grammar));
	parse.grammar.setRuleBody(grammar, negRule, parse.grammar.exprEmpty(grammar));

	immutable table = parse.grammar.addPrattSpec(grammar, numRule, wsRule);
	assert(parse.grammar.addPrattOperator(grammar, table, "+", parse.grammar.OperatorKind.infixLeft, 10, 11, addRule), "add op registers");
	assert(parse.grammar.addPrattOperator(grammar, table, "*", parse.grammar.OperatorKind.infixLeft, 20, 21, mulRule), "mul op registers");
	assert(parse.grammar.addPrattOperator(grammar, table, "-", parse.grammar.OperatorKind.prefix, 0, 30, negRule), "neg op registers");
	parse.grammar.setRuleBody(grammar, exprRule, parse.grammar.exprPratt(grammar, table));
	parse.grammar.setStartRule(grammar, exprRule);

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "Pratt grammar compiles");

	static immutable string input = "1 + -2 * 3";
	auto parsed = parseDocument(compiled, input);
	scope(exit) free(parsed);
	assert(parsed.ok, "Pratt expression parses cleanly");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "Pratt CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, input), "Pratt CST round-trips verbatim");
	const rootKids = parse.cst.childrenOf(parsed.tree.store, parsed.tree.root);
	assert(rootKids.length == 1, "root wraps outer add node");
	assert(parse.cst.syntaxNodeOf(parsed.tree.store, rootKids[0]).ruleId == addRule, "outermost binary operator is lower-precedence '+'");
}

@system unittest {
	// Lexical hook matches multi-quote DOIR raw strings with matching quote counts, and DOIR/DOIR+ fixtures parse real programs cleanly.
	static immutable string doirPeg = import("doir.peg");
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "doir.peg loads");
	immutable hook = parse.grammar.registerLexicalHook(grammar, "raw_string", &parse.grammar.matchMultiQuoteRawString);
	assert(parse.grammar.bindRuleToHook(grammar, "RawString", hook), "RawString binds to lexical hook");
	immutable blockRule = parse.grammar.findRule(grammar, "Block");
	parse.grammar.setRuleDelimiter(grammar, blockRule, parse.grammar.DelimiterKind.braces);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "doir.peg with RawString hook compiles");

	static immutable string doirProgram = "text : bytes = \"\"\"\"nested \"\"\" quotes\"\"\"\"\nf : (v: std.u8) -> std.u8 = {\n\tx : std.u8 = 1\n}\n";
	auto parsed = parseDocument(compiled, doirProgram);
	scope(exit) free(parsed);
	assert(parsed.ok, "real DOIR program with 4-quote raw string and block parses cleanly");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "DOIR CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, doirProgram), "DOIR CST round-trips verbatim");

	// Incremental edit inside the `{ ... }` block reuses all outer entities without reparsing the raw string!
	immutable offsetOfOne = fp.string.find(doirProgram, "1", 0);
	immutable updated = parseIncremental(compiled, parsed.tree.store, parsed.tree.root, parse.cst.SourceEdit(offsetOfOne, offsetOfOne + 1, "42"));
	assert(updated.ok, "incremental edit inside DOIR block succeeds");
	assert(!updated.stats.fellBackToFull, "balanced block edit stays incremental");
	assert(updated.stats.reusedNodes > 0, "outer DOIR CST entities are reused in place");
	assert(updated.stats.reparsedBytes < updated.stats.totalBytes, "only the edited block was reparsed");
}

@system unittest {
	// `@inline` omits wrapper CST nodes, fused char-class loops handle ASCII + UTF-8 + negated classes, and cachedNodeCount stays exact across incremental edits.
	static immutable string pegSrc =
		"prog <- (item ws)* !.\n" ~
		"@inline\n" ~
		"item <- block / word / quoted\n" ~
		"@braces\n" ~
		"block <- '{' ws (word ws)* '}'\n" ~
		"@token\n" ~
		"word <- !keyword ('.' / idStart) ('.' / idCont)*\n" ~
		"keyword <- ('let' / 'fn') !idCont\n" ~
		"@inline\n" ~
		"idStart <- [A-Za-z_\\u00C0-\\uFFFF]\n" ~
		"@inline\n" ~
		"idCont <- [A-Za-z0-9_\\u00C0-\\uFFFF]\n" ~
		"@token\n" ~
		"quoted <- '\"' [^\"\\n]+ '\"'\n" ~
		"@trivia\n" ~
		"ws <- ([ \\t\\r\\n] / comment)*\n" ~
		"@trivia\n" ~
		"comment <- '//' [^\\n]*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "@inline grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "@inline grammar compiles");
	assert(fp.dynarray.size(compiled.firstMasks) > 0, "FIRST-byte guard masks emitted");

	static immutable string sample = "café_世界 \"héllo\" // note\n{ alpha beta }\n";
	auto parsed = parseDocument(compiled, sample);
	scope(exit) free(parsed);
	assert(parsed.ok, "UTF-8, negated class, and @inline rules parse cleanly");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "CST round-trips UTF-8 and comments verbatim");

	immutable itemRule = parse.grammar.findCompiledRule(compiled, "item");
	immutable wordRule = parse.grammar.findCompiledRule(compiled, "word");
	immutable quotedRule = parse.grammar.findCompiledRule(compiled, "quoted");
	immutable blockRule = parse.grammar.findCompiledRule(compiled, "block");
	bool sawBlock = false;
	foreach (child; parse.cst.childrenOf(parsed.tree.store, parsed.tree.root)) {
		immutable childRule = parse.cst.syntaxNodeOf(parsed.tree.store, child).ruleId;
		assert(childRule != itemRule, "@inline rule `item` emits no wrapper CST node");
		if (childRule == blockRule) sawBlock = true;
	}
	assert(sawBlock, "inlined `block` child attached directly to root");
	bool sawWord = false;
	bool sawQuoted = false;
	foreach (token; parse.cst.tokensOf(parsed.tree.store, parsed.tree.root, parsed.tree.root)) {
		if (token.ruleId == wordRule) sawWord = true;
		if (token.ruleId == quotedRule) sawQuoted = true;
	}
	assert(sawWord, "compact DocumentTokens preserves `word` leaf tokens");
	assert(sawQuoted, "compact DocumentTokens preserves `quoted` leaf tokens");

	// Expanded storage mode still materializes leaf tokens directly as ECRS child entities.
	ParseOptions expandedOptions;
	expandedOptions.storageMode = parse.cst.CstStorageMode.expanded;
	auto expandedParsed = parseDocument(compiled, sample, expandedOptions);
	scope(exit) free(expandedParsed);
	assert(expandedParsed.ok, "expanded mode parses cleanly");
	assert(parse.cst.nodeCount(expandedParsed.tree.store, expandedParsed.tree.root) > parse.cst.nodeCount(parsed.tree.store, parsed.tree.root), "expanded mode materializes more entities than compact mode");

	const initialDoc = ecrs.context.findComponent!(parse.cst.DocumentSource)(parsed.tree.store, parsed.tree.root);
	assert(initialDoc !is null, "DocumentSource stored on root");
	assert(initialDoc.cachedNodeCount == parse.cst.nodeCount(parsed.tree.store, parsed.tree.root), "cachedNodeCount matches exact tree size after initial parse");

	immutable alphaPos = fp.string.find(sample, "alpha", 0);
	immutable firstEdit = parseIncremental(compiled, parsed.tree.store, parsed.tree.root, parse.cst.SourceEdit(alphaPos, alphaPos + 5, "gamma delta"));
	assert(firstEdit.ok, "first incremental edit succeeds");
	assert(!firstEdit.stats.fellBackToFull, "first edit stays incremental");
	const afterFirstDoc = ecrs.context.findComponent!(parse.cst.DocumentSource)(parsed.tree.store, parsed.tree.root);
	assert(afterFirstDoc.cachedNodeCount == parse.cst.nodeCount(parsed.tree.store, parsed.tree.root), "cachedNodeCount stays exact after adding nodes incrementally");

	immutable secondEdit = parseIncremental(compiled, parsed.tree.store, parsed.tree.root, parse.cst.SourceEdit(alphaPos, alphaPos + 11, "x"));
	assert(secondEdit.ok, "second incremental edit succeeds");
	assert(!secondEdit.stats.fellBackToFull, "second edit stays incremental");
	const afterSecondDoc = ecrs.context.findComponent!(parse.cst.DocumentSource)(parsed.tree.store, parsed.tree.root);
	assert(afterSecondDoc.cachedNodeCount == parse.cst.nodeCount(parsed.tree.store, parsed.tree.root), "cachedNodeCount stays exact after removing nodes incrementally");
}

@system unittest {
	// VM superinstructions (`scanUntilByte`, `scanUntilTwoBytes`, `matchByteOrJump`, `matchTwoBytesOrJump`, `matchCharClassOrJump`, `jumpIfNotTwoBytes`, `notCharClass`, `notLiteral`, `matchEof`, `skipTriviaFast`) and `@action`-annotated `@token` entity preservation all work end-to-end.
	static immutable string pegSrc =
		"prog <- ws (entry ws term ws)* !.\n" ~
		"entry <- fnDecl / letDecl / quoted / num\n" ~
		"fnDecl <- 'fn' ![a-zA-Z0-9_] ws ident ws ('->' ws ident)?\n" ~
		"letDecl <- 'let' !'!' ws ident\n" ~
		"@token\n" ~
		"@action(test.ident)\n" ~
		"ident <- [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@token\n" ~
		"quoted <- '\"' (!'\"' .)* '\"'\n" ~
		"@token\n" ~
		"num <- [+-]? [0-9]+\n" ~
		"@inline\n" ~
		"term <- ';' / '\\r\\n' / '\\r' / '\\n'\n" ~
		"@trivia\n" ~
		"ws <- ([ \\t\\u00A0] / blockComment)*\n" ~
		"@trivia\n" ~
		"blockComment <- '/*' (!'*/' .)* '*/'\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "superinstruction test grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "superinstruction test grammar compiles");

	bool sawScanByte = false;
	bool sawScanTwo = false;
	bool sawSkipTrivia = false;
	bool sawNotClass = false;
	bool sawNotLit = false;
	bool sawEof = false;
	bool sawByteOrJump = false;
	bool sawTwoOrJump = false;
	bool sawClassOrJump = false;
	bool sawJumpNotTwo = false;
	foreach (i; 0 .. fp.dynarray.size(compiled.code)) {
		const opcode = compiled.code[i].opcode;
		if (opcode == parse.grammar.OpCode.scanUntilByte) sawScanByte = true;
		if (opcode == parse.grammar.OpCode.scanUntilTwoBytes) sawScanTwo = true;
		if (opcode == parse.grammar.OpCode.skipTriviaFast) sawSkipTrivia = true;
		if (opcode == parse.grammar.OpCode.notCharClass) sawNotClass = true;
		if (opcode == parse.grammar.OpCode.notLiteral) sawNotLit = true;
		if (opcode == parse.grammar.OpCode.matchEof) sawEof = true;
		if (opcode == parse.grammar.OpCode.matchByteOrJump) sawByteOrJump = true;
		if (opcode == parse.grammar.OpCode.matchTwoBytesOrJump) sawTwoOrJump = true;
		if (opcode == parse.grammar.OpCode.matchCharClassOrJump) sawClassOrJump = true;
		if (opcode == parse.grammar.OpCode.jumpIfNotTwoBytes) sawJumpNotTwo = true;
	}
	assert(sawScanByte, "emitted OpCode.scanUntilByte");
	assert(sawScanTwo, "emitted OpCode.scanUntilTwoBytes");
	assert(sawSkipTrivia, "emitted OpCode.skipTriviaFast");
	assert(sawNotClass, "emitted OpCode.notCharClass");
	assert(sawNotLit, "emitted OpCode.notLiteral");
	assert(sawEof, "emitted OpCode.matchEof");
	assert(sawByteOrJump, "emitted OpCode.matchByteOrJump");
	assert(sawTwoOrJump, "emitted OpCode.matchTwoBytesOrJump");
	assert(sawClassOrJump, "emitted OpCode.matchCharClassOrJump");
	assert(sawJumpNotTwo, "emitted OpCode.jumpIfNotTwoBytes");

	static immutable string sample = " /* comment */ fn\u00A0foo -> bar\r\nlet baz\n\"hello world\" ; -42\n";
	auto parsed = parseDocument(compiled, sample);
	scope(exit) free(parsed);
	assert(parsed.ok, "superinstructions parse ASCII, comments, and Unicode whitespace bailout cleanly");
	assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "CST invariants hold");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "CST prints losslessly");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "superinstructions preserve every byte verbatim");

	immutable fnDeclRule = parse.grammar.findCompiledRule(compiled, "fnDecl");
	immutable identRule = parse.grammar.findCompiledRule(compiled, "ident");
	immutable entryRule = parse.grammar.findCompiledRule(compiled, "entry");
	immutable numRule = parse.grammar.findCompiledRule(compiled, "num");
	ecrs.registry.EntityId firstEntry = ecrs.registry.invalidEntity;
	ecrs.registry.EntityId lastEntry = ecrs.registry.invalidEntity;
	foreach (child; parse.cst.childrenOf(parsed.tree.store, parsed.tree.root)) {
		if (parse.cst.syntaxNodeOf(parsed.tree.store, child).ruleId == entryRule) {
			if (firstEntry == ecrs.registry.invalidEntity) firstEntry = child;
			lastEntry = child;
		}
	}
	assert(firstEntry != ecrs.registry.invalidEntity, "entry node materialized");
	ecrs.registry.EntityId fnEntity = ecrs.registry.invalidEntity;
	foreach (child; parse.cst.childrenOf(parsed.tree.store, firstEntry)) {
		if (parse.cst.syntaxNodeOf(parsed.tree.store, child).ruleId == fnDeclRule) {
			fnEntity = child;
			break;
		}
	}
	assert(fnEntity != ecrs.registry.invalidEntity, "fnDecl node materialized");
	ecrs.registry.EntityId identEntity = ecrs.registry.invalidEntity;
	foreach (child; parse.cst.childrenOf(parsed.tree.store, fnEntity)) {
		if (parse.cst.syntaxNodeOf(parsed.tree.store, child).ruleId == identRule) {
			identEntity = child;
			break;
		}
	}
	assert(identEntity != ecrs.registry.invalidEntity, "@action-annotated @token rule materializes as ECRS entity even in compact mode");
	assert(parse.cst.textOf(parsed.tree.store, parsed.tree.root, identEntity) == "foo", "materialized @token entity carries exact span");
	immutable numTokenIdx = parse.cst.findDirectTokenByRule(parsed.tree.store, parsed.tree.root, lastEntry, numRule);
	assert(numTokenIdx != fp.pointer.notFound, "findDirectTokenByRule locates non-action @token leaf in DocumentTokens");
	assert(parse.cst.tokenTextOf(parsed.tree.store, parsed.tree.root, parse.cst.documentTokensOf(parsed.tree.store, parsed.tree.root)[numTokenIdx]) == "-42", "DocumentTokens entry matches -42");
	immutable fooOffset = fp.string.find(sample, "foo", 0);
	immutable tokenIdx = parse.cst.tokenAtOffset(parsed.tree.store, parsed.tree.root, fooOffset);
	assert(tokenIdx != fp.pointer.notFound, "tokenAtOffset finds foo");
	assert(parse.cst.tokenTextOf(parsed.tree.store, parsed.tree.root, parse.cst.documentTokensOf(parsed.tree.store, parsed.tree.root)[tokenIdx]) == "foo", "DocumentTokens entry matches foo");
}

@system unittest {
	// Recovery lookahead reaching EOF does not poison later committed failure expectations, and suppressed-leaf unwind stays lossless.
	static immutable string pegSrc =
		"prog <- (stmt~stmt_err(recover_line))* !.\n" ~
		"stmt <- (assign / comment) term\n" ~
		"assign <- id '=' ^stmt_err num\n" ~
		"recover_line <- (recover_brace / (!'\\n' .))* '\\n'?\n" ~
		"recover_brace <- '{' (!'}' .)* '}'\n" ~
		"@token\n" ~
		"id <- [a-z]+\n" ~
		"@token\n" ~
		"num <- [0-9]+\n" ~
		"@trivia\n" ~
		"comment <- '/*' ^stmt_err (!'*/' .)* '*/'\n" ~
		"@inline\n" ~
		"term <- '\\n' / ';' / !.\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "recovery regression grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "recovery regression grammar compiles");

	// Unclosed `{` in first recovery scans to EOF; second failure must not inherit stale `}`.
	ParseOptions opts;
	opts.repair = RepairPolicy.disabled;
	static immutable string multi = "a={\nb=!\n";
	auto parsed = parseDocument(compiled, multi, opts);
	scope(exit) free(parsed);
	assert(parsed.errorCount == 2, "both broken statements report diagnostics");
	assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "recovered CST satisfies all invariants");
	const diags = parse.cst.diagnosticsOf(parsed.tree.store, parsed.tree.root);
	assert(diags.length == 2, "two ECRS diagnostics attached");
	const secondInfo = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(parsed.tree.store, diags[1]);
	assert(!fp.string.equal(secondInfo.expected, "}"), "second error expected token is not poisoned by earlier recovery lookahead");

	// Unterminated @trivia comment committing `^stmt_err` flushes consumed bytes losslessly on unwind.
	static immutable string openComment = "/*unterminated\n";
	auto commentParsed = parseDocument(compiled, openComment, opts);
	scope(exit) free(commentParsed);
	assert(commentParsed.errorCount == 1, "unterminated comment reports one error");
	assert(parse.cst.validateInvariants(commentParsed.tree.store, commentParsed.tree.root), "unterminated comment CST satisfies invariants");
	auto printed = parse.cst.printLossless(commentParsed.tree.store, commentParsed.tree.root);
	assert(!printed.isNull, "unterminated comment CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, openComment), "unterminated comment CST preserves every byte");
}
