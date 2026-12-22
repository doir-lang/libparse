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
	VmInlineBuffers buffers = void;
	VmState state;
	scope(exit) freeVmState(state);
	initVmState(state, buffers, &grammar, source, options, false);

	runRuleWithRecovery(state, startRule);
	if (state.allocationFailed) {
		output.allocationFailed = true;
		return output;
	}
	if (!finalizeTopLevelEvents(state, startRule)) {
		output.allocationFailed = true;
		return output;
	}

	immutable materialized = materializeStateEvents(store, state, 0, options.storageMode);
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
	if (!anchor.isFullReparse && anchor.newEndByte <= updatedSlice.length && tryParseIncrementalAnchor(grammar, store, root, anchor, updatedSlice, options, hooks, output))
		return output;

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
	VmInlineBuffers buffers = void;
	VmState state;
	scope(exit) freeVmState(state);
	ParseOptions probeOptions;
	probeOptions.repair = RepairPolicy.disabled;
	probeOptions.maxSteps = defaultMaxSteps;
	initVmState(state, buffers, &grammar, source, probeOptions, true);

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
	SubprogramResult result;
	VmInlineBuffers buffers = void;
	VmState state;
	scope(exit) freeVmState(state);
	ParseOptions probeOptions;
	probeOptions.repair = RepairPolicy.disabled;
	probeOptions.maxSteps = defaultMaxSteps;
	initVmState(state, buffers, &grammar, source, probeOptions, true);
	state.capturesPtr = result.captures.ptr;
	state.offset = startOffset;
	state.instructionIndex = entryPc;

	if (!runVmLoop(state)) return result;
	foreach (i; 0 .. state.events.count) {
		if (!fp.dynarray.pushBack(result.events, state.events.items[i])) {
			fp.dynarray.free(result.events);
			return SubprogramResult.init;
		}
	}
	result.endOffset = state.offset;
	result.matched = true;
	return result;
}


// --- helpers -----------------------------------------------------------------

private enum FrameKind : ubyte {
	transparent,
	simpleToken,
	entityToken,
	leafTrivia,
	generalTrivia,
	openNode,
	openDelimited,
}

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
	FrameKind frameKind;
	bool emittedOpen;
	bool committed;
	parse.cst.EventKind savedRawLeafKind;
}

private enum ushort maxContextNodes = ushort.max - 1;

private enum ContextNodeKind : ubyte {
	scopeMark,
	captureMark,
	capture,
	indent,
	flag,
	fieldMark,
	fieldClose,
}

private struct ContextNode {
	uint first = 0;
	uint second = 0;
	ushort previous = 0;
	ushort slot = 0;
	ContextNodeKind kind = ContextNodeKind.scopeMark;
	ubyte extra = 0;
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
	parse.cst.EventKind savedRawLeafKind;
	ushort savedContextHead;
	ushort savedContextCount;
	ushort savedScopeMark;
}

private struct RecoverFrame {
	uint handlerPc;
	uint savedCallDepth;
	uint savedChoiceDepth;
	uint savedSuppressDepth;
	uint savedNotDepth;
	parse.grammar.LabelId label;
	parse.cst.EventKind savedRawLeafKind;
	ushort savedContextHead;
	ushort savedContextCount;
	ushort savedScopeMark;
}

private struct FastStack(T, Storage = T) {
	static assert(T.sizeof == Storage.sizeof, "FastStack storage size matches element size");
	static assert(T.alignof == Storage.alignof, "FastStack storage alignment matches element alignment");
	fp.dynarray.DynamicArray!Storage backing;
	T* items = null;
	size_t count = 0;
	size_t capacity = 0;
}

private void fastInitInline(T, Storage)(ref FastStack!(T, Storage) stack, T[] inlineBuf) @trusted {
	stack.items = inlineBuf.ptr;
	stack.count = 0;
	stack.capacity = inlineBuf.length;
}

private bool fastReserve(T, Storage)(ref FastStack!(T, Storage) stack, size_t needed) @trusted {
	if (needed <= stack.capacity) return true;
	immutable wasInline = stack.backing.isNull && stack.count > 0;
	const oldItems = stack.items;
	if (fp.dynarray.reserve(stack.backing, needed) is null) return false;
	auto destination = cast(T*) stack.backing.ptr;
	if (wasInline) {
		foreach (i; 0 .. stack.count) destination[i] = oldItems[i];
	}
	stack.items = destination;
	stack.capacity = fp.dynarray.capacity(stack.backing);
	return true;
}

pragma(inline, false)
private T* fastAllocSlow(T, Storage)(ref FastStack!(T, Storage) stack) @trusted {
	immutable nextCapacity = stack.capacity == 0 ? 16 : stack.capacity * 2;
	if (!fastReserve(stack, nextCapacity)) return null;
	return &stack.items[stack.count++];
}

pragma(inline, true)
private T* fastAlloc(T, Storage)(ref FastStack!(T, Storage) stack) @trusted {
	if (stack.count < stack.capacity)
		return &stack.items[stack.count++];
	return fastAllocSlow(stack);
}

pragma(inline, false)
private bool fastPushSlow(T, Storage)(ref FastStack!(T, Storage) stack, T value) @trusted {
	immutable nextCapacity = stack.capacity == 0 ? 16 : stack.capacity * 2;
	if (!fastReserve(stack, nextCapacity)) return false;
	stack.items[stack.count++] = value;
	return true;
}

pragma(inline, true)
private bool fastPush(T, Storage)(ref FastStack!(T, Storage) stack, T value) @trusted {
	if (stack.count < stack.capacity) {
		stack.items[stack.count++] = value;
		return true;
	}
	return fastPushSlow(stack, value);
}

private void fastFree(T, Storage)(ref FastStack!(T, Storage) stack) @trusted {
	fp.dynarray.free(stack.backing);
	stack = FastStack!(T, Storage).init;
}

version (WebAssembly) {
	private enum size_t inlineCallSlots = 16;
	private enum size_t inlineChoiceSlots = 16;
	private enum size_t inlineEventSlots = 32;
	private enum size_t inlineContextSlots = 16;
} else {
	private enum size_t inlineCallSlots = 32;
	private enum size_t inlineChoiceSlots = 32;
	private enum size_t inlineEventSlots = 128;
	private enum size_t inlineContextSlots = 32;
}

private struct VmInlineBuffers {
	CallFrame[inlineCallSlots] calls = void;
	ChoiceFrame[inlineChoiceSlots] choices = void;
	RecoverFrame[8] recovers = void;
	parse.cst.ParseEvent[inlineEventSlots] events = void;
	ContextNode[inlineContextSlots] contextNodes = void;
}

private bool seedIncrementalContext(ref VmState state, ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId anchorEntity) @trusted {
	ecrs.registry.EntityId[64] ancestors = void;
	size_t depth = 0;
	ecrs.registry.EntityId current = parse.cst.parentOf(store, anchorEntity);
	while (current != ecrs.registry.invalidEntity && depth < ancestors.length) {
		ancestors[depth++] = current;
		if (current == root) break;
		current = parse.cst.parentOf(store, current);
	}
	foreach_reverse (i; 0 .. depth) {
		const node = ecrs.context.findComponent!(parse.cst.SyntaxNode)(store, ancestors[i]);
		if (node is null || node.ruleId >= fp.dynarray.size(grammar.rules)) continue;
		const rule = &grammar.rules[node.ruleId];
		if (rule.layoutScope != parse.grammar.LayoutScopeKind.none) {
			immutable col = computeVisualColumn(state, node.startByte);
			if (col == fp.pointer.notFound) return false;
			if (!pushContextNode(state, ContextNode(cast(uint) col, 0, state.contextHead, 0, ContextNodeKind.indent, 0)))
				return false;
		}
	}
	return true;
}

pragma(inline, false)
private bool tryParseIncrementalAnchor(ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, ecrs.registry.EntityId root, parse.cst.ReparseAnchor anchor, const(char)[] updatedSlice, ParseOptions options, parse.cst.CstChangeHooks hooks, ref IncrementalResult output) @trusted {
	immutable useFullPrefix = grammar.usesContextState;
	const parseSlice = useFullPrefix ? updatedSlice[0 .. anchor.newEndByte] : updatedSlice[anchor.startByte .. anchor.newEndByte];
	immutable baseOffset = useFullPrefix ? 0 : anchor.startByte;
	VmInlineBuffers buffers = void;
	VmState state;
	scope(exit) freeVmState(state);
	initVmState(state, buffers, &grammar, parseSlice, options, false);
	if (useFullPrefix) {
		state.offset = anchor.startByte;
		if (!seedIncrementalContext(state, grammar, store, root, anchor.anchorEntity))
			return false;
	}
	immutable clean = executeSingleRule(state, anchor.ruleId);
	if (!clean || state.offset != parseSlice.length || fp.dynarray.size(state.diagnostics) != 0 || state.allocationFailed)
		return false;
	const prevDoc = ecrs.context.findComponent!(parse.cst.DocumentSource)(store, root);
	immutable totalBefore = (prevDoc !is null && prevDoc.cachedNodeCount > 0) ? prevDoc.cachedNodeCount : parse.cst.nodeCount(store, root);
	immutable replacedBefore = parse.cst.nodeCount(store, anchor.anchorEntity);
	immutable materialized = materializeStateEvents(store, state, baseOffset, options.storageMode);
	immutable newSubtree = materialized.root;
	if (newSubtree == ecrs.registry.invalidEntity) return false;
	if (!parse.cst.replaceSubtreeInStore(store, root, anchor, newSubtree, updatedSlice, hooks)) {
		cast(void) parse.cst.removeSubtree(store, newSubtree);
		return false;
	}
	parse.cst.clearDiagnostics(store, root);
	output.stats.reusedNodes = totalBefore > replacedBefore ? totalBefore - replacedBefore : 0;
	output.stats.reparsedNodes = materialized.nodeCount;
	output.stats.reparsedBytes = anchor.newEndByte - anchor.startByte;
	output.stats.fellBackToFull = false;
	output.root = root;
	output.stepsExecuted = state.stepsExecuted;
	output.errorCount = 0;
	output.ok = true;
	assert(parse.cst.validateInvariants(store, root), "incrementally reparsed CST satisfies invariants");
	return true;
}

private struct VmState {
	// Hot fields placed first for compact 1-byte struct-offset addressing in the VM loop.
	size_t sourceLen;
	uint suppressEventsDepth;
	uint notLookaheadDepth;
	uint eventCoalesceFloor;
	parse.cst.EventKind rawLeafKind = parse.cst.EventKind.leafToken;
	bool allocationFailed;
	const(parse.grammar.CharClassSpan)* classesPtr;
	const(parse.grammar.ByteSet)* masksPtr;
	const(parse.grammar.FastTriviaSpec)* fastTriviaPtr;
	const(ubyte)* fastTriviaTablesPtr;
	const(parse.grammar.KeywordSetSpec)* keywordSetsPtr;
	const(uint)* keywordLiteralsPtr;
	const(parse.grammar.TokenPairSpec)* tokenPairsPtr;
	const(ubyte)* tokenPairContPtr;
	const(fp.string.String)* literalsPtr;
	const(parse.grammar.CompiledRule)* rulesPtr;
	const(parse.grammar.PredictTable)* predictTablesPtr;
	FastStack!(parse.cst.ParseEvent, parse.cst.TokenEntry) events;
	FastStack!CallFrame callStack;
	FastStack!ChoiceFrame choiceStack;
	FastStack!RecoverFrame recoverStack;
	FastStack!ContextNode contextArena;
	ushort contextHead;
	ushort activeScopeMark;
	ushort contextReclaimFloor;
	size_t cachedLineStart;
	size_t cachedLineEnd;
	const(char)[] customErrorMessage;
	const(parse.grammar.CompiledGrammar)* grammar;
	const(parse.grammar.Instruction)[] codeSlice;
	const(parse.grammar.CompiledRule)[] rulesSlice;
	const(parse.grammar.CharClassSpan)[] classesSlice;
	const(parse.grammar.ByteSet)[] masksSlice;
	const(parse.grammar.FastTriviaSpec)[] fastTriviaSlice;
	const(parse.grammar.KeywordSetSpec)[] keywordSetsSlice;
	const(uint)[] keywordLiteralsSlice;
	const(fp.string.String)[] literalsSlice;
	const(char)[] source;
	ParseOptions options;
	uint instructionIndex;
	size_t offset;
	size_t stepsExecuted;
	size_t burstBudget;
	size_t repairsDone;
	size_t furthestOffset;
	const(char)[] furthestExpected;
	size_t lastFailOffset = size_t.max;
	const(char)[] lastFailExpected;
	parse.grammar.LabelId activeLabel;
	parse.grammar.RuleId[maxRuleStackSuffix] furthestStack;
	ubyte furthestStackLen;
	fp.dynarray.DynamicArray!(parse.cst.DiagnosticInfo) diagnostics;
	MetaCapture* capturesPtr;
	bool inProbe;
	bool tokenOpen;
	size_t tokenStartOffset;
	size_t tokenEventMark;
	parse.grammar.TokenKind activeTokenKind;
}

private void initVmState(ref VmState state, ref VmInlineBuffers buffers, const(parse.grammar.CompiledGrammar)* grammar, const(char)[] source, ParseOptions options, bool inProbe) @trusted {
	static assert(CallFrame.sizeof == 32, "CallFrame is a compact 32-byte frame");
	static assert(ChoiceFrame.sizeof == 32, "ChoiceFrame is a compact 32-byte frame");
	state.grammar = grammar;
	state.codeSlice = fp.dynarray.slice(grammar.code);
	state.rulesSlice = fp.dynarray.slice(grammar.rules);
	state.classesSlice = fp.dynarray.slice(grammar.charClasses);
	state.masksSlice = fp.dynarray.slice(grammar.firstMasks);
	state.fastTriviaSlice = fp.dynarray.slice(grammar.fastTrivia);
	state.keywordSetsSlice = fp.dynarray.slice(grammar.keywordSets);
	state.keywordLiteralsSlice = fp.dynarray.slice(grammar.keywordLiterals);
	state.literalsSlice = fp.dynarray.slice(grammar.literals);
	state.rulesPtr = state.rulesSlice.ptr;
	state.classesPtr = state.classesSlice.ptr;
	state.masksPtr = state.masksSlice.ptr;
	state.fastTriviaPtr = state.fastTriviaSlice.ptr;
	state.fastTriviaTablesPtr = cast(const(ubyte)*) fp.dynarray.slice(grammar.fastTriviaTables).ptr;
	state.keywordSetsPtr = state.keywordSetsSlice.ptr;
	state.keywordLiteralsPtr = state.keywordLiteralsSlice.ptr;
	state.tokenPairsPtr = fp.dynarray.slice(grammar.tokenPairs).ptr;
	state.tokenPairContPtr = cast(const(ubyte)*) fp.dynarray.slice(grammar.tokenPairContTables).ptr;
	state.literalsPtr = state.literalsSlice.ptr;
	state.predictTablesPtr = fp.dynarray.slice(grammar.predictTables).ptr;
	state.source = source;
	state.sourceLen = source.length;
	state.options = options;
	if (!inProbe && state.options.maxSteps == defaultMaxSteps) {
		immutable scaled = source.length <= size_t.max / 2048 ? source.length * 2048 : size_t.max;
		if (scaled > state.options.maxSteps) state.options.maxSteps = scaled;
	}
	state.inProbe = inProbe;
	state.activeLabel = parse.grammar.invalidLabel;
	state.activeTokenKind = parse.grammar.invalidToken;
	state.suppressEventsDepth = 0;
	state.notLookaheadDepth = 0;
	state.eventCoalesceFloor = 0;
	state.rawLeafKind = parse.cst.EventKind.leafToken;
	fastInitInline(state.callStack, buffers.calls[]);
	fastInitInline(state.choiceStack, buffers.choices[]);
	fastInitInline(state.recoverStack, buffers.recovers[]);
	fastInitInline(state.events, buffers.events[]);
	fastInitInline(state.contextArena, buffers.contextNodes[]);
	state.contextHead = 0;
	state.activeScopeMark = 0;
	state.contextReclaimFloor = 0;
	state.cachedLineStart = 0;
	state.cachedLineEnd = 0;
	state.customErrorMessage = null;
	if (!inProbe && source.length >= 256)
		cast(void) fastReserve(state.events, source.length / 3 + 192);
}

private void freeVmState(ref VmState state) {
	fastFree(state.callStack);
	fastFree(state.choiceStack);
	fastFree(state.recoverStack);
	fastFree(state.events);
	fastFree(state.contextArena);
	fp.dynarray.free(state.diagnostics);
}

private parse.cst.MaterializedRoot materializeStateEvents(ref ecrs.context.Context store, ref VmState state, size_t baseOffset, parse.cst.CstStorageMode mode) @trusted {
	immutable flagsMode = (fp.dynarray.size(state.diagnostics) == 0 || state.options.advisor.tryErrorProduction is null)
		? parse.cst.EventFlagsMode.precomputed : parse.cst.EventFlagsMode.compute;
	if (!state.events.backing.isNull) {
		immutable eventCount = state.events.count;
		state.events.items = null;
		state.events.count = 0;
		state.events.capacity = 0;
		return parse.cst.materializeEventsInPlaceCounted(store, state.events.backing, eventCount, baseOffset, mode, flagsMode);
	}
	return parse.cst.materializeEventsCounted(store, state.events.items[0 .. state.events.count], baseOffset, mode, flagsMode);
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
private void syncCoalesceFloor(ref VmState state) @trusted {
	uint floor = state.choiceStack.count > 0 ? state.choiceStack.items[state.choiceStack.count - 1].savedEvents : 0;
	if (state.grammar.hasFields && state.events.count > floor) floor = cast(uint) state.events.count;
	state.eventCoalesceFloor = floor;
}

pragma(inline, true)
private size_t contextArenaFloor(ref const VmState state) @trusted {
	size_t floor = state.contextReclaimFloor;
	if (state.choiceStack.count > 0) {
		immutable choiceFloor = state.choiceStack.items[state.choiceStack.count - 1].savedContextCount;
		if (choiceFloor > floor) floor = choiceFloor;
	}
	if (state.recoverStack.count > 0) {
		immutable recFloor = state.recoverStack.items[state.recoverStack.count - 1].savedContextCount;
		if (recFloor > floor) floor = recFloor;
	}
	return floor;
}

pragma(inline, true)
private bool pushContextNode(ref VmState state, ContextNode node) @trusted {
	if (state.contextArena.count >= maxContextNodes) return false;
	if (!fastPush(state.contextArena, node)) {
		state.allocationFailed = true;
		return false;
	}
	state.contextHead = cast(ushort) state.contextArena.count;
	return true;
}

private void unwindContextToCallDepth(ref VmState state, size_t targetCallDepth) @trusted {
	while (state.activeScopeMark > 0) {
		immutable markIdx = state.activeScopeMark - 1;
		immutable mark = state.contextArena.items[markIdx];
		if (mark.second <= targetCallDepth) break;
		state.contextHead = mark.previous;
		state.activeScopeMark = cast(ushort) mark.first;
		if (markIdx >= contextArenaFloor(state))
			state.contextArena.count = markIdx;
	}
	while (state.contextHead > 0) {
		immutable nodeIdx = state.contextHead - 1;
		immutable node = state.contextArena.items[nodeIdx];
		if ((node.kind != ContextNodeKind.captureMark && node.kind != ContextNodeKind.fieldMark) || node.second <= targetCallDepth)
			break;
		state.contextHead = node.previous;
		if (nodeIdx >= contextArenaFloor(state) && nodeIdx + 1 == state.contextArena.count)
			state.contextArena.count = nodeIdx;
	}
}

private const(char)[] resolveExpectLabel(ref const VmState state, size_t offset, const(char)[] fallback) @trusted {
	for (size_t i = state.callStack.count; i > 0; --i) {
		const frame = &state.callStack.items[i - 1];
		const rule = &state.rulesPtr[frame.ruleId];
		if (fp.string.size(rule.expectLabel) == 0) continue;
		if (frame.startOffset == offset || rule.role == parse.grammar.RuleRole.token)
			return fp.string.slice(rule.expectLabel);
	}
	return fallback;
}

pragma(inline, true)
private bool tryPushRawLeafFast(ref VmState state, uint startByte, uint endByte) @trusted {
	immutable kind = state.rawLeafKind;
	if (state.events.count > state.eventCoalesceFloor) {
		auto previous = &state.events.items[state.events.count - 1];
		if (previous.kind == kind && previous.ruleId == parse.grammar.invalidRule && previous.tokenKind == parse.grammar.invalidToken && previous.endByte == startByte) {
			previous.endByte = endByte;
			return true;
		}
	}
	if (state.events.count >= state.events.capacity) return false;
	auto slot = &state.events.items[state.events.count++];
	slot.startByte = startByte;
	slot.endByte = endByte;
	slot.ruleId = parse.grammar.invalidRule;
	slot.tokenKind = parse.grammar.invalidToken;
	slot.kind = kind;
	slot.flags = kind == parse.cst.EventKind.leafTrivia ? parse.cst.NodeFlag.hasTrivia : 0;
	return true;
}

pragma(inline, true)
private bool pushRawLeafEvent(ref VmState state, uint startByte, uint endByte) @trusted {
	if (tryPushRawLeafFast(state, startByte, endByte)) return true;
	immutable flags = state.rawLeafKind == parse.cst.EventKind.leafTrivia ? parse.cst.NodeFlag.hasTrivia : 0;
	return pushDirectEvent(state, startByte, endByte, parse.grammar.invalidRule, parse.grammar.invalidToken, state.rawLeafKind, flags);
}

pragma(inline, true)
private bool pushEvent(ref VmState state, parse.cst.ParseEvent event) @trusted {
	if (state.suppressEventsDepth > 0) return true;
	// Never mutate an event behind an active backtrack mark, or rollback cannot undo its endByte.
	if (event.ruleId == parse.grammar.invalidRule && event.tokenKind == parse.grammar.invalidToken && (event.kind == parse.cst.EventKind.leafToken || event.kind == parse.cst.EventKind.leafTrivia)) {
		if (state.events.count > state.eventCoalesceFloor) {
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
private void noteFailureAt(ref VmState state, size_t offset, const(char)[] expected) @trusted {
	if (state.notLookaheadDepth != 0) return;
	const resolved = resolveExpectLabel(state, offset, expected);
	if (offset != state.lastFailOffset || resolved.length > 0) {
		state.lastFailOffset = offset;
		state.lastFailExpected = resolved;
	}
	if (offset >= state.furthestOffset) {
		state.offset = offset;
		recordFailureSite(state, resolved);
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
	const rule = &state.rulesPtr[ruleId];
	immutable eventMark = cast(uint) state.events.count;
	immutable prevSuppress = state.suppressEventsDepth;
	immutable prevRawKind = state.rawLeafKind;
	bool emittedOpen = false;
	FrameKind frameKind = FrameKind.transparent;
	if (rule.role == parse.grammar.RuleRole.token) {
		++state.suppressEventsDepth;
		frameKind = rule.actionKind != parse.grammar.ActionKind.none ? FrameKind.entityToken : FrameKind.simpleToken;
	} else if (rule.isLeafTrivia) {
		++state.suppressEventsDepth;
		frameKind = FrameKind.leafTrivia;
	} else if (rule.role != parse.grammar.RuleRole.inlined && !rule.isPureTrivia && state.suppressEventsDepth == 0) {
		immutable delimited = rule.delimiterKind != parse.grammar.DelimiterKind.none;
		immutable nodeFlags = delimited ? parse.cst.NodeFlag.delimited : parse.cst.NodeFlag.none;
		if (!pushDirectEvent(state, cast(uint) state.offset, cast(uint) state.offset, ruleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, nodeFlags))
			return false;
		emittedOpen = true;
		if (rule.role == parse.grammar.RuleRole.trivia) frameKind = FrameKind.generalTrivia;
		else frameKind = delimited ? FrameKind.openDelimited : FrameKind.openNode;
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
	frame.frameKind = frameKind;
	frame.emittedOpen = emittedOpen;
	frame.committed = false;
	frame.savedRawLeafKind = prevRawKind;
	state.rawLeafKind = rule.role == parse.grammar.RuleRole.trivia ? parse.cst.EventKind.leafTrivia : parse.cst.EventKind.leafToken;
	if (rule.recoveryPc != parse.grammar.noTarget && state.recoverStack.count < maxRecoverDepth) {
		if (!fastPush(state.recoverStack, RecoverFrame(rule.recoveryPc, cast(uint) state.callStack.count, cast(uint) state.choiceStack.count, state.suppressEventsDepth, state.notLookaheadDepth, rule.recoveryLabel, state.rawLeafKind, state.contextHead, cast(ushort) state.contextArena.count, state.activeScopeMark))) {
			state.suppressEventsDepth = prevSuppress;
			state.rawLeafKind = prevRawKind;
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
	state.rawLeafKind = frame.savedRawLeafKind;

	final switch (frame.frameKind) {
		case FrameKind.simpleToken:
			if (state.suppressEventsDepth == 0 && !pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafToken, 0))
				return false;
			break;
		case FrameKind.entityToken:
			if (state.suppressEventsDepth == 0 && !pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.entityToken, 0))
				return false;
			break;
		case FrameKind.leafTrivia:
			if (state.suppressEventsDepth == 0 && state.offset > frame.startOffset && !pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
				return false;
			break;
		case FrameKind.transparent:
			break;
		case FrameKind.openNode:
			if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0))
				return false;
			break;
		case FrameKind.openDelimited:
			if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.delimited))
				return false;
			break;
		case FrameKind.generalTrivia:
			if (!hasNestedRuleEvents(state, frame.openEventIndex + 1)) {
				state.events.count = frame.openEventIndex;
				if (state.offset > frame.startOffset && !pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
					return false;
			} else if (!pushDirectEvent(state, frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0)) {
				return false;
			}
			break;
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
	private alias TailHandler = StepStatus function(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @nogc nothrow;

	private TailHandler[parse.grammar.OpCode.max + 1] buildTailHandlers() @safe {
		TailHandler[parse.grammar.OpCode.max + 1] table = &tailFallback;
		table[parse.grammar.OpCode.halt] = &tailHalt;
		table[parse.grammar.OpCode.matchLiteral] = &tailMatchLiteral;
		table[parse.grammar.OpCode.matchLiteralToken] = &tailMatchLiteralToken;
		table[parse.grammar.OpCode.matchByte] = &tailMatchByte;
		table[parse.grammar.OpCode.matchTwoBytes] = &tailMatchTwoBytes;
		table[parse.grammar.OpCode.matchByteOrJump] = &tailMatchByteOrJump;
		table[parse.grammar.OpCode.matchTwoBytesOrJump] = &tailMatchTwoBytesOrJump;
		table[parse.grammar.OpCode.matchByteToken] = &tailMatchByteToken;
		table[parse.grammar.OpCode.matchByteTrivia] = &tailMatchByteTrivia;
		table[parse.grammar.OpCode.matchTokenPair] = &tailMatchTokenPair;
		table[parse.grammar.OpCode.matchTokenPairTrivia] = &tailMatchTokenPairTrivia;
		table[parse.grammar.OpCode.matchCharClass] = &tailMatchCharClass;
		table[parse.grammar.OpCode.matchCharClassOrJump] = &tailMatchCharClassOrJump;
		table[parse.grammar.OpCode.matchCharClassStar] = &tailMatchCharClassStar;
		table[parse.grammar.OpCode.matchCharClassPlus] = &tailMatchCharClassPlus;
		table[parse.grammar.OpCode.matchCharClassPair] = &tailMatchCharClassPair;
		table[parse.grammar.OpCode.notCharClass] = &tailNotCharClass;
		table[parse.grammar.OpCode.notLiteral] = &tailNotLiteral;
		table[parse.grammar.OpCode.notKeywordSet] = &tailNotKeywordSet;
		table[parse.grammar.OpCode.peekByte] = &tailPeekByte;
		table[parse.grammar.OpCode.matchEof] = &tailMatchEof;
		table[parse.grammar.OpCode.scanUntilByte] = &tailScanUntilByte;
		table[parse.grammar.OpCode.scanUntilTwoBytes] = &tailScanUntilTwoBytes;
		table[parse.grammar.OpCode.skipTriviaFast] = &tailSkipTriviaFast;
		table[parse.grammar.OpCode.call] = &tailCall;
		table[parse.grammar.OpCode.callToken] = &tailCallToken;
		table[parse.grammar.OpCode.callTokenTrivia] = &tailCallTokenTrivia;
		table[parse.grammar.OpCode.ret] = &tailRet;
		table[parse.grammar.OpCode.choice] = &tailChoice;
		table[parse.grammar.OpCode.commit] = &tailCommit;
		table[parse.grammar.OpCode.partialCommit] = &tailPartialCommit;
		table[parse.grammar.OpCode.backCommit] = &tailBackCommit;
		table[parse.grammar.OpCode.failTwice] = &tailFailTwice;
		table[parse.grammar.OpCode.cut] = &tailCut;
		table[parse.grammar.OpCode.pushRecover] = &tailPushRecover;
		table[parse.grammar.OpCode.popRecover] = &tailPopRecover;
		table[parse.grammar.OpCode.predict] = &tailPredict;
		table[parse.grammar.OpCode.jumpIfNotFirst] = &tailJumpIfNotFirst;
		table[parse.grammar.OpCode.jumpIfNotByte] = &tailJumpIfNotByte;
		table[parse.grammar.OpCode.jumpIfNotTwoBytes] = &tailJumpIfNotTwoBytes;
		table[parse.grammar.OpCode.guardTriviaByte] = &tailGuardTriviaByte;
		table[parse.grammar.OpCode.matchTriviaByteOrJump] = &tailMatchTriviaByteOrJump;
		table[parse.grammar.OpCode.jump] = &tailJump;
		return table;
	}

	private static immutable TailHandler[parse.grammar.OpCode.max + 1] tailHandlers = buildTailHandlers();

	pragma(inline, true)
	private StepStatus tailDispatch(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (budget == 0) {
			state.instructionIndex = codeIndex;
			state.offset = offset;
			state.stepsExecuted += state.burstBudget;
			return StepStatus.continued;
		}
		return tailHandlers[codePtr[codeIndex].opcode](state, codePtr, sourcePtr, codeIndex, offset, budget - 1);
	}

	pragma(inline, false)
	private StepStatus tailHandleFail(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (!state.allocationFailed && state.choiceStack.count > 0 && state.activeLabel == parse.grammar.invalidLabel && state.customErrorMessage.length == 0) {
			const top = &state.choiceStack.items[state.choiceStack.count - 1];
			if (!top.committed && findCommittedCallAbove(*state, top.savedCallDepth) == fp.pointer.notFound) {
				--state.choiceStack.count;
				state.suppressEventsDepth = top.savedSuppressDepth;
				state.notLookaheadDepth = top.savedNotDepth;
				state.rawLeafKind = top.savedRawLeafKind;
				state.events.count = top.savedEvents;
				state.callStack.count = top.savedCallDepth;
				state.recoverStack.count = top.savedRecoverDepth;
				state.contextHead = top.savedContextHead;
				state.contextArena.count = top.savedContextCount;
				state.activeScopeMark = top.savedScopeMark;
				syncCoalesceFloor(*state);
				return tailDispatch(state, codePtr, sourcePtr, top.failPc, top.savedOffset, budget);
			}
		}
		state.instructionIndex = codeIndex;
		state.offset = offset;
		state.stepsExecuted += state.burstBudget - budget;
		return StepStatus.failed;
	}

	pragma(inline, false)
	private StepStatus tailFailLiteral(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		noteFailureAt(*state, offset, fp.string.slice(state.literalsPtr[codePtr[codeIndex].operand]));
		return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	pragma(inline, false)
	private StepStatus tailFailChar(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		noteFailureAt(*state, offset, "character");
		return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	pragma(inline, false)
	private StepStatus tailFailEof(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		noteFailureAt(*state, offset, "end of input");
		return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	pragma(inline, false)
	private StepStatus tailFailNone(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		noteFailureAt(*state, offset, null);
		return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailHalt(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		cast(void) codePtr;
		cast(void) sourcePtr;
		state.instructionIndex = codeIndex;
		state.offset = offset;
		state.stepsExecuted += state.burstBudget - budget;
		return StepStatus.halted;
	}

	// wrapper: tail-call dispatch table entry for OpCode.jump
	private StepStatus tailJump(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		return tailDispatch(state, codePtr, sourcePtr, codePtr[codeIndex].operand, offset, budget);
	}

	private StepStatus tailJumpIfNotFirst(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		const mask = &state.masksPtr[instruction.aux];
		bool allowed = mask.matchesEof;
		if (offset < state.sourceLen) {
			immutable nextByte = cast(ubyte) sourcePtr[offset];
			allowed = (mask.bits[nextByte >> 6] & (1UL << (nextByte & 63))) != 0;
		}
		return tailDispatch(state, codePtr, sourcePtr, allowed ? codeIndex + 1 : instruction.operand, offset, budget);
	}

	private StepStatus tailJumpIfNotByte(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable matched = offset < state.sourceLen && sourcePtr[offset] == cast(char) instruction.aux;
		return tailDispatch(state, codePtr, sourcePtr, matched ? codeIndex + 1 : instruction.operand, offset, budget);
	}

	private StepStatus tailJumpIfNotTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		immutable matched = offset + 2 <= state.sourceLen && sourcePtr[offset] == firstByte && sourcePtr[offset + 1] == secondByte;
		return tailDispatch(state, codePtr, sourcePtr, matched ? codeIndex + 1 : instruction.operand, offset, budget);
	}

	pragma(inline, true)
	private size_t scanAsciiTriviaTable(const(char)* sourcePtr, size_t sourceLen, size_t start, const(ubyte)* triviaTable) @trusted {
		size_t cursor = start;
		while (cursor < sourceLen) {
			immutable kind = triviaTable[cast(ubyte) sourcePtr[cursor]];
			if (kind != 1) {
				if (kind == 2) return fp.pointer.notFound;
				break;
			}
			++cursor;
		}
		return cursor;
	}

	private StepStatus tailGuardTriviaByte(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) instruction.aux << 8);
		immutable cursor = scanAsciiTriviaTable(sourcePtr, state.sourceLen, offset, triviaTable);
		if (cursor == fp.pointer.notFound)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		immutable matched = cursor < state.sourceLen && cast(ubyte) sourcePtr[cursor] == instruction.flags;
		return tailDispatch(state, codePtr, sourcePtr, matched ? codeIndex + 1 : instruction.operand, offset, budget);
	}

	private StepStatus tailMatchTriviaByteOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) instruction.aux << 8);
		immutable cursor = scanAsciiTriviaTable(sourcePtr, state.sourceLen, offset, triviaTable);
		if (cursor == fp.pointer.notFound)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		if (cursor >= state.sourceLen || cast(ubyte) sourcePtr[cursor] != instruction.flags)
			return tailDispatch(state, codePtr, sourcePtr, instruction.operand, offset, budget);
		immutable nextOffset = cursor + 1;
		uint nextPc = codeIndex + 2;
		size_t finalOffset = nextOffset;
		uint afterIdx = uint.max;
		if (codePtr[nextPc].opcode == parse.grammar.OpCode.skipTriviaFast) {
			immutable candidateIdx = codePtr[nextPc].operand;
			const afterTable = state.fastTriviaTablesPtr + (cast(size_t) candidateIdx << 8);
			immutable afterCursor = scanAsciiTriviaTable(sourcePtr, state.sourceLen, nextOffset, afterTable);
			if (afterCursor != fp.pointer.notFound) {
				finalOffset = afterCursor;
				afterIdx = candidateIdx;
				++nextPc;
			}
		}
		if (state.suppressEventsDepth == 0) {
			if (state.events.count + 3 > state.events.capacity)
				return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
			if (cursor > offset) {
				auto triviaSlot = &state.events.items[state.events.count++];
				triviaSlot.startByte = cast(uint) offset;
				triviaSlot.endByte = cast(uint) cursor;
				triviaSlot.ruleId = state.fastTriviaPtr[instruction.aux].ruleId;
				triviaSlot.tokenKind = parse.grammar.invalidToken;
				triviaSlot.kind = parse.cst.EventKind.leafTrivia;
				triviaSlot.flags = parse.cst.NodeFlag.hasTrivia;
			}
			cast(void) tryPushRawLeafFast(*state, cast(uint) cursor, cast(uint) nextOffset);
			if (finalOffset > nextOffset) {
				auto afterSlot = &state.events.items[state.events.count++];
				afterSlot.startByte = cast(uint) nextOffset;
				afterSlot.endByte = cast(uint) finalOffset;
				afterSlot.ruleId = state.fastTriviaPtr[afterIdx].ruleId;
				afterSlot.tokenKind = parse.grammar.invalidToken;
				afterSlot.kind = parse.cst.EventKind.leafTrivia;
				afterSlot.flags = parse.cst.NodeFlag.hasTrivia;
			}
		}
		return tailDispatch(state, codePtr, sourcePtr, nextPc, finalOffset, budget);
	}

	private StepStatus tailPredict(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const table = &state.predictTablesPtr[codePtr[codeIndex].operand];
		immutable target = offset < state.sourceLen ? table.targets[cast(ubyte) sourcePtr[offset]] : table.eofTarget;
		if (target != parse.grammar.noTarget)
			return tailDispatch(state, codePtr, sourcePtr, target, offset, budget);
		return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchByte(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.sourceLen && sourcePtr[offset] == cast(char) instruction.aux) {
			immutable nextOffset = offset + 1;
			if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
		}
		return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		if (offset + 2 <= state.sourceLen && sourcePtr[offset] == firstByte && sourcePtr[offset + 1] == secondByte) {
			immutable nextOffset = offset + 2;
			if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
		}
		return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchByteOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.sourceLen && sourcePtr[offset] == cast(char) instruction.aux) {
			immutable nextOffset = offset + 1;
			uint nextPc = codeIndex + 1;
			if (codePtr[nextPc].opcode == parse.grammar.OpCode.skipTriviaFast) {
				immutable triviaIdx = codePtr[nextPc].operand;
				const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) triviaIdx << 8);
				immutable cursor = scanAsciiTriviaTable(sourcePtr, state.sourceLen, nextOffset, triviaTable);
				if (cursor != fp.pointer.notFound) {
					if (state.suppressEventsDepth == 0) {
						if (state.events.count + 2 > state.events.capacity)
							return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
						cast(void) tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset);
						if (cursor > nextOffset) {
							auto triviaSlot = &state.events.items[state.events.count++];
							triviaSlot.startByte = cast(uint) nextOffset;
							triviaSlot.endByte = cast(uint) cursor;
							triviaSlot.ruleId = state.fastTriviaPtr[triviaIdx].ruleId;
							triviaSlot.tokenKind = parse.grammar.invalidToken;
							triviaSlot.kind = parse.cst.EventKind.leafTrivia;
							triviaSlot.flags = parse.cst.NodeFlag.hasTrivia;
						}
					}
					return tailDispatch(state, codePtr, sourcePtr, codeIndex + 2, cursor, budget);
				}
			}
			if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			return tailDispatch(state, codePtr, sourcePtr, nextPc, nextOffset, budget);
		}
		return tailDispatch(state, codePtr, sourcePtr, instruction.operand, offset, budget);
	}

	private StepStatus tailMatchTwoBytesOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		immutable firstByte = cast(char)(instruction.aux & 0xFF);
		immutable secondByte = cast(char)(instruction.aux >> 8);
		if (offset + 2 <= state.sourceLen && sourcePtr[offset] == firstByte && sourcePtr[offset + 1] == secondByte) {
			immutable nextOffset = offset + 2;
			if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
		}
		return tailDispatch(state, codePtr, sourcePtr, instruction.operand, offset, budget);
	}

	private StepStatus tailMatchByteToken(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.sourceLen && sourcePtr[offset] == cast(char) instruction.flags) {
			immutable nextOffset = offset + 1;
			if (state.suppressEventsDepth == 0) {
				if (state.events.count >= state.events.capacity)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				auto slot = &state.events.items[state.events.count++];
				slot.startByte = cast(uint) offset;
				slot.endByte = cast(uint) nextOffset;
				slot.ruleId = instruction.aux;
				slot.tokenKind = parse.grammar.invalidToken;
				slot.kind = parse.cst.EventKind.leafToken;
				slot.flags = 0;
			}
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
		}
		return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchByteTrivia(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset >= state.sourceLen || sourcePtr[offset] != cast(char) instruction.aux)
			return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable byteEnd = offset + 1;
		immutable triviaIdx = codePtr[codeIndex + 1].operand;
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) triviaIdx << 8);
		immutable cursor = scanAsciiTriviaTable(sourcePtr, state.sourceLen, byteEnd, triviaTable);
		if (cursor == fp.pointer.notFound)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		if (state.suppressEventsDepth == 0) {
			if (state.events.count + 2 > state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			cast(void) tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) byteEnd);
			if (cursor > byteEnd) {
				auto triviaSlot = &state.events.items[state.events.count++];
				triviaSlot.startByte = cast(uint) byteEnd;
				triviaSlot.endByte = cast(uint) cursor;
				triviaSlot.ruleId = state.fastTriviaPtr[triviaIdx].ruleId;
				triviaSlot.tokenKind = parse.grammar.invalidToken;
				triviaSlot.kind = parse.cst.EventKind.leafTrivia;
				triviaSlot.flags = parse.cst.NodeFlag.hasTrivia;
			}
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 2, cursor, budget);
	}

	private StepStatus tailMatchLiteral(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const literal = fp.string.slice(state.literalsPtr[codePtr[codeIndex].operand]);
		immutable litLen = literal.length;
		if (offset + litLen <= state.sourceLen) {
			bool ok = true;
			foreach (i; 0 .. litLen) {
				if (sourcePtr[offset + i] != literal.ptr[i]) {
					ok = false;
					break;
				}
			}
			if (ok) {
				immutable nextOffset = offset + litLen;
				if (litLen > 0 && state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
			}
		}
		return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchLiteralToken(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		const literal = fp.string.slice(state.literalsPtr[instruction.operand]);
		if (offset + literal.length > state.sourceLen || sourcePtr[offset .. offset + literal.length] != literal)
			return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable nextOffset = offset + literal.length;
		if (state.suppressEventsDepth == 0) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = cast(uint) offset;
			slot.endByte = cast(uint) nextOffset;
			slot.ruleId = parse.grammar.invalidRule;
			slot.tokenKind = instruction.aux;
			slot.kind = parse.cst.EventKind.leafToken;
			slot.flags = 0;
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
	}

	private StepStatus tailMatchCharClass(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (offset >= state.sourceLen)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable lead = cast(ubyte) sourcePtr[offset];
		if (lead >= 128)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const span = &state.classesPtr[codePtr[codeIndex].operand];
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable nextOffset = offset + 1;
		if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
	}

	private StepStatus tailMatchCharClassOrJump(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset >= state.sourceLen)
			return tailDispatch(state, codePtr, sourcePtr, instruction.operand, offset, budget);
		immutable lead = cast(ubyte) sourcePtr[offset];
		if (lead >= 128)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const span = &state.classesPtr[instruction.aux];
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0)
			return tailDispatch(state, codePtr, sourcePtr, instruction.operand, offset, budget);
		immutable nextOffset = offset + 1;
		if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) nextOffset))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
	}

	private StepStatus tailMatchCharClassStar(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const span = &state.classesPtr[codePtr[codeIndex].operand];
		immutable bits0 = span.asciiBits[0];
		immutable bits1 = span.asciiBits[1];
		immutable sourceLen = state.sourceLen;
		size_t cursor = offset;
		while (cursor < sourceLen) {
			immutable lead = cast(ubyte) sourcePtr[cursor];
			if (lead >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable word = lead < 64 ? bits0 : bits1;
			if ((word & (1UL << (lead & 63))) == 0) break;
			++cursor;
		}
		if (cursor > offset && state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) cursor))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailMatchCharClassPlus(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const span = &state.classesPtr[codePtr[codeIndex].operand];
		immutable bits0 = span.asciiBits[0];
		immutable bits1 = span.asciiBits[1];
		immutable sourceLen = state.sourceLen;
		size_t cursor = offset;
		while (cursor < sourceLen) {
			immutable lead = cast(ubyte) sourcePtr[cursor];
			if (lead >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable word = lead < 64 ? bits0 : bits1;
			if ((word & (1UL << (lead & 63))) == 0) break;
			++cursor;
		}
		if (cursor == offset)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) cursor))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailMatchCharClassPair(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		if (offset >= sourceLen)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable lead = cast(ubyte) sourcePtr[offset];
		if (lead >= 128)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable ins = codePtr[codeIndex];
		const firstSpan = &state.classesPtr[ins.aux];
		if ((firstSpan.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const starSpan = &state.classesPtr[ins.operand];
		immutable bits0 = starSpan.asciiBits[0];
		immutable bits1 = starSpan.asciiBits[1];
		size_t cursor = offset + 1;
		while (cursor < sourceLen) {
			immutable character = cast(ubyte) sourcePtr[cursor];
			if (character >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable word = character < 64 ? bits0 : bits1;
			if ((word & (1UL << (character & 63))) == 0) break;
			++cursor;
		}
		if (state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) cursor))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailNotCharClass(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (offset >= state.sourceLen)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		immutable lead = cast(ubyte) sourcePtr[offset];
		if (lead >= 128)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const span = &state.classesPtr[codePtr[codeIndex].operand];
		if ((span.asciiBits[lead >> 6] & (1UL << (lead & 63))) != 0)
			return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	private StepStatus tailNotLiteral(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const literal = fp.string.slice(state.literalsPtr[codePtr[codeIndex].operand]);
		immutable litLen = literal.length;
		if (offset + litLen <= state.sourceLen) {
			bool ok = true;
			foreach (i; 0 .. litLen) {
				if (sourcePtr[offset + i] != literal.ptr[i]) {
					ok = false;
					break;
				}
			}
			if (ok) return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	pragma(inline, false)
	private StepStatus tailNotKeywordSetSlow(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		const spec = &state.keywordSetsPtr[codePtr[codeIndex].operand];
		immutable lead = sourcePtr[offset];
		immutable sourceLen = state.sourceLen;
		const kwLits = state.keywordLiteralsPtr + spec.literalStart;
		foreach (i; 0 .. spec.literalCount) {
			const lit = fp.string.slice(state.literalsPtr[kwLits[i]]);
			if (lit.ptr[0] != lead || offset + lit.length > sourceLen) continue;
			bool eq = true;
			foreach (j; 1 .. lit.length) {
				if (sourcePtr[offset + j] != lit.ptr[j]) {
					eq = false;
					break;
				}
			}
			if (!eq) continue;
			if (spec.boundaryClass == parse.grammar.noTarget)
				return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterPos = offset + lit.length;
			if (afterPos >= sourceLen)
				return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterByte = cast(ubyte) sourcePtr[afterPos];
			if (afterByte >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			const bSpan = &state.classesPtr[spec.boundaryClass];
			if ((bSpan.asciiBits[afterByte >> 6] & (1UL << (afterByte & 63))) == 0)
				return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
			break;
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	private StepStatus tailNotKeywordSet(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (offset >= state.sourceLen)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		immutable lead = cast(ubyte) sourcePtr[offset];
		const spec = &state.keywordSetsPtr[codePtr[codeIndex].operand];
		if (lead >= 128 || (spec.firstAsciiBits[lead >> 6] & (1UL << (lead & 63))) == 0)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		return tailNotKeywordSetSlow(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailPeekByte(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable instruction = codePtr[codeIndex];
		if (offset < state.sourceLen && sourcePtr[offset] == cast(char) instruction.aux)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		return tailFailLiteral(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailMatchEof(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (offset >= state.sourceLen)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		return tailFailEof(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}

	private StepStatus tailScanUntilByte(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable stopByte = cast(char) codePtr[codeIndex].operand;
		immutable sourceLen = state.sourceLen;
		size_t cursor = offset;
		while (cursor < sourceLen && sourcePtr[cursor] != stopByte)
			++cursor;
		if (cursor > offset && state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) cursor))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailScanUntilTwoBytes(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable packed = codePtr[codeIndex].operand;
		immutable firstByte = cast(char)(packed & 0xFF);
		immutable secondByte = cast(char)((packed >> 8) & 0xFF);
		immutable sourceLen = state.sourceLen;
		size_t cursor = offset;
		while (cursor < sourceLen) {
			if (sourcePtr[cursor] == firstByte && cursor + 1 < sourceLen && sourcePtr[cursor + 1] == secondByte)
				break;
			++cursor;
		}
		if (cursor > offset && state.suppressEventsDepth == 0 && !tryPushRawLeafFast(*state, cast(uint) offset, cast(uint) cursor))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailSkipTriviaFast(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		if (offset >= sourceLen)
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
		immutable specIdx = codePtr[codeIndex].operand;
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) specIdx << 8);
		immutable cursor = scanAsciiTriviaTable(sourcePtr, sourceLen, offset, triviaTable);
		if (cursor == fp.pointer.notFound)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		if (cursor > offset && state.suppressEventsDepth == 0) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = cast(uint) offset;
			slot.endByte = cast(uint) cursor;
			slot.ruleId = state.fastTriviaPtr[specIdx].ruleId;
			slot.tokenKind = parse.grammar.invalidToken;
			slot.kind = parse.cst.EventKind.leafTrivia;
			slot.flags = parse.cst.NodeFlag.hasTrivia;
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	pragma(inline, false)
	private StepStatus tailMatchTokenPairKw(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		const pairSpec = &state.tokenPairsPtr[codePtr[codeIndex].operand];
		const kwSpec = &state.keywordSetsPtr[pairSpec.keywordSetIndex];
		immutable lead = sourcePtr[offset];
		const kwLits = state.keywordLiteralsPtr + kwSpec.literalStart;
		foreach (i; 0 .. kwSpec.literalCount) {
			const lit = fp.string.slice(state.literalsPtr[kwLits[i]]);
			if (lit.ptr[0] != lead || offset + lit.length > sourceLen) continue;
			bool eq = true;
			foreach (j; 1 .. lit.length) {
				if (sourcePtr[offset + j] != lit.ptr[j]) {
					eq = false;
					break;
				}
			}
			if (!eq) continue;
			if (kwSpec.boundaryClass == parse.grammar.noTarget)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterPos = offset + lit.length;
			if (afterPos >= sourceLen)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterByte = cast(ubyte) sourcePtr[afterPos];
			if (afterByte >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			const bSpan = &state.classesPtr[kwSpec.boundaryClass];
			if ((bSpan.asciiBits[afterByte >> 6] & (1UL << (afterByte & 63))) == 0)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			break;
		}
		immutable leadByte = cast(ubyte) lead;
		if ((pairSpec.firstAsciiBits[leadByte >> 6] & (1UL << (leadByte & 63))) == 0)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const contTable = state.tokenPairContPtr + (cast(size_t) codePtr[codeIndex].operand << 8);
		size_t cursor = offset + 1;
		while (cursor < sourceLen) {
			immutable flags = contTable[cast(ubyte) sourcePtr[cursor]];
			if ((flags & 0x01) == 0) {
				if ((flags & 0x02) != 0)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				break;
			}
			++cursor;
		}
		if (state.suppressEventsDepth == 0) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = cast(uint) offset;
			slot.endByte = cast(uint) cursor;
			slot.ruleId = pairSpec.ruleId;
			slot.tokenKind = parse.grammar.invalidToken;
			slot.kind = parse.cst.EventKind.leafToken;
			slot.flags = 0;
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	private StepStatus tailMatchTokenPair(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		if (offset >= sourceLen)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable pairIdx = codePtr[codeIndex].operand;
		const charTable = state.tokenPairContPtr + (cast(size_t) pairIdx << 8);
		immutable lead = cast(ubyte) sourcePtr[offset];
		immutable leadFlags = charTable[lead];
		const spec = &state.tokenPairsPtr[pairIdx];
		if ((leadFlags & 0x1E) != 0x04) {
			if ((leadFlags & 0x02) != 0)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x10) != 0 && offset + 1 < sourceLen && cast(ubyte) sourcePtr[offset + 1] == spec.bailSecondByte)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x08) != 0 && tokenPairKwMightMatch(spec, sourcePtr, sourceLen, offset, lead))
				return tailMatchTokenPairKw(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x04) == 0)
				return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		}
		size_t cursor = offset + 1;
		while (cursor < sourceLen) {
			immutable flags = charTable[cast(ubyte) sourcePtr[cursor]];
			if ((flags & 0x01) == 0) {
				if ((flags & 0x02) != 0)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				break;
			}
			++cursor;
		}
		if (state.suppressEventsDepth == 0) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = cast(uint) offset;
			slot.endByte = cast(uint) cursor;
			slot.ruleId = spec.ruleId;
			slot.tokenKind = parse.grammar.invalidToken;
			slot.kind = parse.cst.EventKind.leafToken;
			slot.flags = 0;
		}
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, cursor, budget);
	}

	pragma(inline, true)
	private bool emitTokenAndTriviaFast(VmState* state, size_t offset, size_t tokEnd, size_t cursor, parse.grammar.RuleId tokenRule, parse.grammar.RuleId triviaRule) @trusted {
		if (state.suppressEventsDepth != 0) return true;
		immutable baseIdx = state.events.count;
		if (baseIdx + 2 > state.events.capacity) return false;
		auto slot = state.events.items + baseIdx;
		slot[0].startByte = cast(uint) offset;
		slot[0].endByte = cast(uint) tokEnd;
		slot[0].ruleId = tokenRule;
		slot[0].tokenKind = parse.grammar.invalidToken;
		slot[0].kind = parse.cst.EventKind.leafToken;
		slot[0].flags = 0;
		if (cursor > tokEnd) {
			slot[1].startByte = cast(uint) tokEnd;
			slot[1].endByte = cast(uint) cursor;
			slot[1].ruleId = triviaRule;
			slot[1].tokenKind = parse.grammar.invalidToken;
			slot[1].kind = parse.cst.EventKind.leafTrivia;
			slot[1].flags = parse.cst.NodeFlag.hasTrivia;
			state.events.count = baseIdx + 2;
		} else {
			state.events.count = baseIdx + 1;
		}
		return true;
	}

	pragma(inline, false)
	private StepStatus tailMatchTokenPairTriviaKw(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		const pairSpec = &state.tokenPairsPtr[codePtr[codeIndex].operand];
		const kwSpec = &state.keywordSetsPtr[pairSpec.keywordSetIndex];
		immutable lead = sourcePtr[offset];
		const kwLits = state.keywordLiteralsPtr + kwSpec.literalStart;
		foreach (i; 0 .. kwSpec.literalCount) {
			const lit = fp.string.slice(state.literalsPtr[kwLits[i]]);
			if (lit.ptr[0] != lead || offset + lit.length > sourceLen) continue;
			bool eq = true;
			foreach (j; 1 .. lit.length) {
				if (sourcePtr[offset + j] != lit.ptr[j]) {
					eq = false;
					break;
				}
			}
			if (!eq) continue;
			if (kwSpec.boundaryClass == parse.grammar.noTarget)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterPos = offset + lit.length;
			if (afterPos >= sourceLen)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable afterByte = cast(ubyte) sourcePtr[afterPos];
			if (afterByte >= 128)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			const bSpan = &state.classesPtr[kwSpec.boundaryClass];
			if ((bSpan.asciiBits[afterByte >> 6] & (1UL << (afterByte & 63))) == 0)
				return tailFailNone(state, codePtr, sourcePtr, codeIndex, offset, budget);
			break;
		}
		immutable leadByte = cast(ubyte) lead;
		if ((pairSpec.firstAsciiBits[leadByte >> 6] & (1UL << (leadByte & 63))) == 0)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const contTable = state.tokenPairContPtr + (cast(size_t) codePtr[codeIndex].operand << 8);
		size_t tokEnd = offset + 1;
		ubyte stopByte = 0;
		while (tokEnd < sourceLen) {
			immutable character = cast(ubyte) sourcePtr[tokEnd];
			immutable flags = contTable[character];
			if ((flags & 0x01) == 0) {
				if ((flags & 0x02) != 0)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				stopByte = character;
				break;
			}
			++tokEnd;
		}
		immutable triviaIdx = codePtr[codeIndex + 1].operand;
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) triviaIdx << 8);
		size_t cursor = tokEnd;
		if (tokEnd < sourceLen) {
			immutable stopKind = triviaTable[stopByte];
			if (stopKind == 1) {
				cursor = scanAsciiTriviaTable(sourcePtr, sourceLen, tokEnd + 1, triviaTable);
				if (cursor == fp.pointer.notFound)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			} else if (stopKind == 2) {
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			}
		}
		if (!emitTokenAndTriviaFast(state, offset, tokEnd, cursor, pairSpec.ruleId, state.fastTriviaPtr[triviaIdx].ruleId))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 2, cursor, budget);
	}

	private StepStatus tailMatchTokenPairTrivia(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable sourceLen = state.sourceLen;
		if (offset >= sourceLen)
			return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable pairIdx = codePtr[codeIndex].operand;
		const charTable = state.tokenPairContPtr + (cast(size_t) pairIdx << 8);
		immutable lead = cast(ubyte) sourcePtr[offset];
		immutable leadFlags = charTable[lead];
		const spec = &state.tokenPairsPtr[pairIdx];
		if ((leadFlags & 0x1E) != 0x04) {
			if ((leadFlags & 0x02) != 0)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x10) != 0 && offset + 1 < sourceLen && cast(ubyte) sourcePtr[offset + 1] == spec.bailSecondByte)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x08) != 0 && tokenPairKwMightMatch(spec, sourcePtr, sourceLen, offset, lead))
				return tailMatchTokenPairTriviaKw(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if ((leadFlags & 0x04) == 0)
				return tailFailChar(state, codePtr, sourcePtr, codeIndex, offset, budget);
		}
		size_t tokEnd = offset + 1;
		ubyte stopByte = 0;
		while (tokEnd < sourceLen) {
			immutable character = cast(ubyte) sourcePtr[tokEnd];
			immutable flags = charTable[character];
			if ((flags & 0x01) == 0) {
				if ((flags & 0x02) != 0)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				stopByte = character;
				break;
			}
			++tokEnd;
		}
		immutable triviaIdx = codePtr[codeIndex + 1].operand;
		const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) triviaIdx << 8);
		size_t cursor = tokEnd;
		if (tokEnd < sourceLen) {
			immutable stopKind = triviaTable[stopByte];
			if (stopKind == 1) {
				cursor = scanAsciiTriviaTable(sourcePtr, sourceLen, tokEnd + 1, triviaTable);
				if (cursor == fp.pointer.notFound)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			} else if (stopKind == 2) {
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			}
		}
		if (!emitTokenAndTriviaFast(state, offset, tokEnd, cursor, spec.ruleId, state.fastTriviaPtr[triviaIdx].ruleId))
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 2, cursor, budget);
	}

	private StepStatus tailCallTokenTrivia(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable ins = codePtr[codeIndex];
		immutable sourceLen = state.sourceLen;
		if (offset < sourceLen && sourcePtr[offset] == cast(char) ins.flags) {
			immutable tokEnd = offset + 1;
			immutable triviaIdx = codePtr[codeIndex + 1].operand;
			const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) triviaIdx << 8);
			immutable cursor = scanAsciiTriviaTable(sourcePtr, sourceLen, tokEnd, triviaTable);
			if (cursor == fp.pointer.notFound)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			if (!emitTokenAndTriviaFast(state, offset, tokEnd, cursor, ins.aux, state.fastTriviaPtr[triviaIdx].ruleId))
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 2, cursor, budget);
		}
		return tailCallToken(state, codePtr, sourcePtr, codeIndex, offset, budget);
	}
	private StepStatus tailCallToken(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable ins = codePtr[codeIndex];
		if (ins.flags != 0 && offset < state.sourceLen && sourcePtr[offset] == cast(char) ins.flags) {
			immutable nextOffset = offset + 1;
			if (state.suppressEventsDepth == 0) {
				if (state.events.count >= state.events.capacity)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				auto slot = &state.events.items[state.events.count++];
				slot.startByte = cast(uint) offset;
				slot.endByte = cast(uint) nextOffset;
				slot.ruleId = ins.aux;
				slot.tokenKind = parse.grammar.invalidToken;
				slot.kind = parse.cst.EventKind.leafToken;
				slot.flags = 0;
			}
			return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, nextOffset, budget);
		}
		if (state.callStack.count >= state.callStack.capacity || state.callStack.count >= maxCallDepth)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable prevSuppress = state.suppressEventsDepth;
		state.suppressEventsDepth = prevSuppress + 1;
		auto frame = &state.callStack.items[state.callStack.count++];
		frame.returnPc = codeIndex + 1;
		frame.ruleId = ins.aux;
		frame.startOffset = cast(uint) offset;
		frame.openEventIndex = cast(uint) state.events.count;
		frame.commitLabel = parse.grammar.invalidLabel;
		frame.recoverBase = cast(ushort) state.recoverStack.count;
		frame.choiceBase = cast(ushort) state.choiceStack.count;
		frame.savedSuppressDepth = cast(ushort) prevSuppress;
		frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		frame.frameKind = FrameKind.simpleToken;
		frame.emittedOpen = false;
		frame.committed = false;
		frame.savedRawLeafKind = state.rawLeafKind;
		state.rawLeafKind = parse.cst.EventKind.leafToken;
		return tailDispatch(state, codePtr, sourcePtr, ins.operand, offset, budget);
	}

	private StepStatus tailCall(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable ruleId = codePtr[codeIndex].operand;
		const rule = &state.rulesPtr[ruleId];
		if (state.callStack.count >= state.callStack.capacity || state.callStack.count >= maxCallDepth || rule.recoveryPc != parse.grammar.noTarget)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable eventMark = cast(uint) state.events.count;
		immutable prevSuppress = state.suppressEventsDepth;
		bool emittedOpen = false;
		FrameKind frameKind = FrameKind.transparent;
		if (rule.role == parse.grammar.RuleRole.token) {
			state.suppressEventsDepth = prevSuppress + 1;
			frameKind = rule.actionKind != parse.grammar.ActionKind.none ? FrameKind.entityToken : FrameKind.simpleToken;
		} else if (rule.isLeafTrivia) {
			state.suppressEventsDepth = prevSuppress + 1;
			frameKind = FrameKind.leafTrivia;
		} else if (rule.role != parse.grammar.RuleRole.inlined && !rule.isPureTrivia && prevSuppress == 0) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			immutable delimited = rule.delimiterKind != parse.grammar.DelimiterKind.none;
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = cast(uint) offset;
			slot.endByte = cast(uint) offset;
			slot.ruleId = ruleId;
			slot.tokenKind = parse.grammar.invalidToken;
			slot.kind = parse.cst.EventKind.openNode;
			slot.flags = delimited ? parse.cst.NodeFlag.delimited : 0;
			emittedOpen = true;
			if (rule.role == parse.grammar.RuleRole.trivia) frameKind = FrameKind.generalTrivia;
			else frameKind = delimited ? FrameKind.openDelimited : FrameKind.openNode;
		}
		auto frame = &state.callStack.items[state.callStack.count++];
		frame.returnPc = codeIndex + 1;
		frame.ruleId = ruleId;
		frame.startOffset = cast(uint) offset;
		frame.openEventIndex = eventMark;
		frame.commitLabel = parse.grammar.invalidLabel;
		frame.recoverBase = cast(ushort) state.recoverStack.count;
		frame.choiceBase = cast(ushort) state.choiceStack.count;
		frame.savedSuppressDepth = cast(ushort) prevSuppress;
		frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		frame.frameKind = frameKind;
		frame.emittedOpen = emittedOpen;
		frame.committed = false;
		frame.savedRawLeafKind = state.rawLeafKind;
		state.rawLeafKind = rule.role == parse.grammar.RuleRole.trivia ? parse.cst.EventKind.leafTrivia : parse.cst.EventKind.leafToken;
		return tailDispatch(state, codePtr, sourcePtr, rule.entryPc, offset, budget);
	}

	private StepStatus tailRet(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.callStack.count == 0)
			return tailHalt(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const frame = &state.callStack.items[state.callStack.count - 1];
		immutable kind = frame.frameKind;
		if (kind == FrameKind.simpleToken) {
			if (frame.savedSuppressDepth == 0) {
				if (state.events.count >= state.events.capacity)
					return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
				auto slot = &state.events.items[state.events.count++];
				slot.startByte = frame.startOffset;
				slot.endByte = cast(uint) offset;
				slot.ruleId = frame.ruleId;
				slot.tokenKind = parse.grammar.invalidToken;
				slot.kind = parse.cst.EventKind.leafToken;
				slot.flags = 0;
			}
		} else if (kind == FrameKind.openNode || kind == FrameKind.openDelimited) {
			if (state.events.count >= state.events.capacity)
				return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
			auto slot = &state.events.items[state.events.count++];
			slot.startByte = frame.startOffset;
			slot.endByte = cast(uint) offset;
			slot.ruleId = frame.ruleId;
			slot.tokenKind = parse.grammar.invalidToken;
			slot.kind = parse.cst.EventKind.closeNode;
			slot.flags = kind == FrameKind.openDelimited ? parse.cst.NodeFlag.delimited : 0;
		} else if (kind != FrameKind.transparent) {
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		}
		--state.callStack.count;
		state.recoverStack.count = frame.recoverBase;
		state.suppressEventsDepth = frame.savedSuppressDepth;
		state.notLookaheadDepth = frame.savedNotDepth;
		state.rawLeafKind = frame.savedRawLeafKind;
		immutable returnPc = frame.returnPc;
		if (state.callStack.count == 0 && returnPc >= state.codeSlice.length)
			return tailHalt(state, codePtr, sourcePtr, returnPc, offset, budget);
		return tailDispatch(state, codePtr, sourcePtr, returnPc, offset, budget);
	}

	private StepStatus tailChoice(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.choiceStack.count >= state.choiceStack.capacity || state.choiceStack.count >= maxChoiceDepth)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable instruction = codePtr[codeIndex];
		auto frame = &state.choiceStack.items[state.choiceStack.count++];
		immutable evCount = cast(uint) state.events.count;
		frame.failPc = instruction.operand;
		frame.savedOffset = cast(uint) offset;
		frame.savedEvents = evCount;
		frame.commitLabel = parse.grammar.invalidLabel;
		frame.savedCallDepth = cast(ushort) state.callStack.count;
		frame.savedRecoverDepth = cast(ushort) state.recoverStack.count;
		frame.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
		frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		frame.committed = false;
		frame.savedRawLeafKind = state.rawLeafKind;
		frame.savedContextHead = state.contextHead;
		frame.savedContextCount = cast(ushort) state.contextArena.count;
		frame.savedScopeMark = state.activeScopeMark;
		state.eventCoalesceFloor = evCount;
		if (instruction.flags != 0) ++state.notLookaheadDepth;
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	private StepStatus tailCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.choiceStack.count > 0) --state.choiceStack.count;
		syncCoalesceFloor(*state);
		return tailDispatch(state, codePtr, sourcePtr, codePtr[codeIndex].operand, offset, budget);
	}

	private StepStatus tailPartialCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.choiceStack.count == 0)
			return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
		auto top = &state.choiceStack.items[state.choiceStack.count - 1];
		if (offset == top.savedOffset) {
			immutable exitPc = top.failPc;
			--state.choiceStack.count;
			syncCoalesceFloor(*state);
			return tailDispatch(state, codePtr, sourcePtr, exitPc, offset, budget);
		}
		immutable evCount = cast(uint) state.events.count;
		top.savedOffset = cast(uint) offset;
		top.savedEvents = evCount;
		top.savedCallDepth = cast(ushort) state.callStack.count;
		top.savedRecoverDepth = cast(ushort) state.recoverStack.count;
		top.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
		top.savedNotDepth = cast(ushort) state.notLookaheadDepth;
		top.savedRawLeafKind = state.rawLeafKind;
		top.savedContextHead = state.contextHead;
		top.savedContextCount = cast(ushort) state.contextArena.count;
		top.savedScopeMark = state.activeScopeMark;
		state.eventCoalesceFloor = evCount;
		return tailDispatch(state, codePtr, sourcePtr, codePtr[codeIndex].operand, offset, budget);
	}

	private StepStatus tailBackCommit(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.choiceStack.count == 0)
			return tailHandleFail(state, codePtr, sourcePtr, codeIndex, offset, budget);
		const top = &state.choiceStack.items[--state.choiceStack.count];
		state.suppressEventsDepth = top.savedSuppressDepth;
		state.notLookaheadDepth = top.savedNotDepth;
		state.rawLeafKind = top.savedRawLeafKind;
		state.events.count = top.savedEvents;
		state.callStack.count = top.savedCallDepth;
		state.recoverStack.count = top.savedRecoverDepth;
		state.contextHead = top.savedContextHead;
		state.contextArena.count = top.savedContextCount;
		state.activeScopeMark = top.savedScopeMark;
		syncCoalesceFloor(*state);
		return tailDispatch(state, codePtr, sourcePtr, codePtr[codeIndex].operand, top.savedOffset, budget);
	}

	private StepStatus tailFailTwice(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		size_t failOffset = offset;
		if (state.choiceStack.count > 0) {
			const top = &state.choiceStack.items[--state.choiceStack.count];
			failOffset = top.savedOffset;
			state.suppressEventsDepth = top.savedSuppressDepth;
			state.notLookaheadDepth = top.savedNotDepth;
			state.rawLeafKind = top.savedRawLeafKind;
			state.events.count = top.savedEvents;
			state.callStack.count = top.savedCallDepth;
			state.recoverStack.count = top.savedRecoverDepth;
			state.contextHead = top.savedContextHead;
			state.contextArena.count = top.savedContextCount;
			state.activeScopeMark = top.savedScopeMark;
			syncCoalesceFloor(*state);
		}
		return tailHandleFail(state, codePtr, sourcePtr, codeIndex, failOffset, budget);
	}

	private StepStatus tailCut(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		immutable label = codePtr[codeIndex].operand;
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
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	private StepStatus tailPushRecover(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.recoverStack.count >= state.recoverStack.capacity || state.recoverStack.count >= maxRecoverDepth)
			return tailFallback(state, codePtr, sourcePtr, codeIndex, offset, budget);
		immutable instruction = codePtr[codeIndex];
		immutable recLabel = instruction.aux == ushort.max ? parse.grammar.invalidLabel : cast(parse.grammar.LabelId) instruction.aux;
		auto frame = &state.recoverStack.items[state.recoverStack.count++];
		frame.handlerPc = instruction.operand;
		frame.savedCallDepth = cast(uint) state.callStack.count;
		frame.savedChoiceDepth = cast(uint) state.choiceStack.count;
		frame.savedSuppressDepth = state.suppressEventsDepth;
		frame.savedNotDepth = state.notLookaheadDepth;
		frame.label = recLabel;
		frame.savedRawLeafKind = state.rawLeafKind;
		frame.savedContextHead = state.contextHead;
		frame.savedContextCount = cast(ushort) state.contextArena.count;
		frame.savedScopeMark = state.activeScopeMark;
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	private StepStatus tailPopRecover(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		if (state.recoverStack.count > 0) --state.recoverStack.count;
		return tailDispatch(state, codePtr, sourcePtr, codeIndex + 1, offset, budget);
	}

	pragma(inline, false)
	private StepStatus tailFallback(VmState* state, const(parse.grammar.Instruction)* codePtr, const(char)* sourcePtr, uint codeIndex, size_t offset, size_t budget) @trusted {
		state.instructionIndex = codeIndex;
		state.offset = offset;
		immutable status = stepInstruction(*state, codePtr[codeIndex]);
		if (status == StepStatus.continued && !state.allocationFailed && state.instructionIndex < state.codeSlice.length)
			return tailDispatch(state, codePtr, sourcePtr, state.instructionIndex, state.offset, budget);
		if (status == StepStatus.failed)
			return tailHandleFail(state, codePtr, sourcePtr, state.instructionIndex, state.offset, budget);
		state.stepsExecuted += state.burstBudget - budget;
		return status;
	}

	private bool runVmLoop(ref VmState state) @trusted {
		const codePtr = state.codeSlice.ptr;
		const sourcePtr = state.source.ptr;
		immutable codeSize = state.codeSlice.length;
		immutable maxSteps = state.options.maxSteps;
		version (assert) enum size_t burstSize = 128;
		else enum size_t burstSize = 16_384;

		while (state.instructionIndex < codeSize && !state.allocationFailed) {
			if (state.stepsExecuted >= maxSteps) return false;
			immutable remaining = maxSteps - state.stepsExecuted;
			immutable chunk = remaining < burstSize ? remaining : burstSize;
			state.burstBudget = chunk;
			immutable status = tailDispatch(&state, codePtr, sourcePtr, state.instructionIndex, state.offset, chunk);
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
		case parse.grammar.OpCode.matchLiteralToken:
			return execMatchLiteralToken(state, instruction.operand, instruction.aux);
		case parse.grammar.OpCode.matchByte:
			return execMatchByte(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTwoBytes:
			return execMatchTwoBytes(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchByteOrJump:
			return execMatchByteOrJump(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTwoBytesOrJump:
			return execMatchTwoBytesOrJump(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchByteToken:
			return execMatchByteToken(state, cast(char) instruction.flags, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTokenPair:
			return execMatchTokenPair(state, instruction.operand);
		case parse.grammar.OpCode.matchCharClass:
			return execMatchCharClass(state, instruction.operand);
		case parse.grammar.OpCode.matchCharClassOrJump:
			return execMatchCharClassOrJump(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchCharClassStar:
			return execMatchCharClassLoop(state, instruction.operand, false);
		case parse.grammar.OpCode.matchCharClassPlus:
			return execMatchCharClassLoop(state, instruction.operand, true);
		case parse.grammar.OpCode.matchCharClassPair:
			return execMatchCharClassPair(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.skipTriviaFast:
			return execSkipTriviaFast(state, instruction.operand);
		case parse.grammar.OpCode.call:
			if (!enterRule(state, instruction.operand, state.instructionIndex + 1)) return StepStatus.failed;
			state.instructionIndex = state.rulesSlice.ptr[instruction.operand].entryPc;
			return StepStatus.continued;
		case parse.grammar.OpCode.callToken:
			return execCallToken(state, instruction);
		case parse.grammar.OpCode.ret:
			if (!leaveRule(state)) return StepStatus.halted;
			immutable finished = state.callStack.count == 0 && state.instructionIndex >= state.codeSlice.length;
			return finished ? StepStatus.halted : StepStatus.continued;
		case parse.grammar.OpCode.jump:
			state.instructionIndex = instruction.operand;
			return StepStatus.continued;
		case parse.grammar.OpCode.jumpIfNotFirst:
			return execJumpIfNotFirst(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.predict:
			return execPredict(state, instruction.operand);
		default:
			return stepExtendedInstruction(state, instruction);
	}
}

pragma(inline, true)
private StepStatus stepExtendedInstruction(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.jumpIfNotByte:
			return execJumpIfNotByte(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.jumpIfNotTwoBytes:
			return execJumpIfNotTwoBytes(state, instruction.aux, instruction.operand);
		case parse.grammar.OpCode.guardTriviaByte:
			return execGuardTriviaByte(state, instruction.aux, instruction.flags, instruction.operand);
		case parse.grammar.OpCode.matchTriviaByteOrJump:
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.matchByteTrivia:
			return execMatchByte(state, cast(char) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.matchTokenPairTrivia:
			return execMatchTokenPair(state, instruction.operand);
		case parse.grammar.OpCode.callTokenTrivia:
			return execCallToken(state, instruction);
		case parse.grammar.OpCode.notCharClass:
			return execNotCharClass(state, instruction.operand);
		case parse.grammar.OpCode.notLiteral:
			return execNotLiteral(state, instruction.operand);
		case parse.grammar.OpCode.notKeywordSet:
			return execNotKeywordSet(state, instruction.operand);
		case parse.grammar.OpCode.peekByte:
			return execPeekByte(state, cast(char) instruction.aux, instruction.operand);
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
			state.eventCoalesceFloor = cast(uint) state.events.count; // `closeToken` drops events past the mark, so none may merge into one before it.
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
			if (state.capturesPtr !is null && instruction.operand < maxMetaCaptures) {
				state.capturesPtr[instruction.operand].startByte = state.offset;
				state.capturesPtr[instruction.operand].valid = false;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.OpCode.captureMetaEnd:
			if (state.capturesPtr !is null && instruction.operand < maxMetaCaptures) {
				state.capturesPtr[instruction.operand].endByte = state.offset;
				state.capturesPtr[instruction.operand].valid = true;
			}
			++state.instructionIndex;
			return StepStatus.continued;
		default:
			return execContextInstruction(state, instruction);
	}
}

private StepStatus execContextInstruction(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	switch (instruction.opcode) {
		case parse.grammar.OpCode.failNever:
			return StepStatus.failed;
		case parse.grammar.OpCode.failMessage:
			return execFailMessage(state, instruction.operand, instruction.aux);
		case parse.grammar.OpCode.scopeEnter:
			return execScopeEnter(state);
		case parse.grammar.OpCode.scopeExit:
			return execScopeExit(state);
		case parse.grammar.OpCode.captureBegin:
			return execCaptureBegin(state, instruction.operand);
		case parse.grammar.OpCode.captureEnd:
			return execCaptureEnd(state, instruction.operand);
		case parse.grammar.OpCode.matchBackref:
			return execMatchBackref(state, instruction.operand, instruction.flags);
		case parse.grammar.OpCode.scanUntilBackref:
			return execScanUntilBackref(state, instruction.operand, instruction.aux, instruction.flags);
		case parse.grammar.OpCode.layoutOp:
			return execLayoutOp(state, cast(parse.grammar.LayoutOpKind) instruction.aux, instruction.operand);
		case parse.grammar.OpCode.fieldBegin:
			return execFieldBegin(state, instruction.operand);
		case parse.grammar.OpCode.fieldEnd:
			return execFieldEnd(state, instruction.operand);
		case parse.grammar.OpCode.matchKeywordSet:
			return execMatchKeywordSet(state, instruction.operand);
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
			syncCoalesceFloor(state);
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
				state.rawLeafKind = top.savedRawLeafKind;
				state.events.count = top.savedEvents;
				state.callStack.count = top.savedCallDepth;
				state.recoverStack.count = top.savedRecoverDepth;
				state.contextHead = top.savedContextHead;
				state.contextArena.count = top.savedContextCount;
				state.activeScopeMark = top.savedScopeMark;
				syncCoalesceFloor(state);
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
			if (!fastPush(state.recoverStack, RecoverFrame(instruction.operand, cast(uint) state.callStack.count, cast(uint) state.choiceStack.count, state.suppressEventsDepth, state.notLookaheadDepth, recLabel, state.rawLeafKind, state.contextHead, cast(ushort) state.contextArena.count, state.activeScopeMark))) {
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
private StepStatus execJumpIfNotByte(ref VmState state, char expectedByte, uint skipTarget) @trusted {
	if (state.offset < state.source.length && state.source.ptr[state.offset] == expectedByte) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	state.instructionIndex = skipTarget;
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
private bool tokenPairKwMightMatch(const(parse.grammar.TokenPairSpec)* spec, const(char)* sourcePtr, size_t sourceLen, size_t offset, ubyte lead) @trusted {
	if (spec.kwMinLen == 0 || offset + spec.kwMinLen > sourceLen) return false;
	if (spec.kwMinLen == 1) return true;
	immutable uint hash = spec.kwMinLen >= 3
		? ((cast(uint) lead * 23u + cast(uint) cast(ubyte) sourcePtr[offset + 1] * 7u + cast(uint) cast(ubyte) sourcePtr[offset + 2]) & 127u)
		: ((((cast(uint) lead << 4) + cast(uint) lead) ^ cast(uint) cast(ubyte) sourcePtr[offset + 1]) & 127u);
	return (spec.kwPairHashBits[hash >> 6] & (1UL << (hash & 63))) != 0;
}

pragma(inline, true)
private StepStatus execGuardTriviaByte(ref VmState state, ushort specIndex, ubyte expectedByte, uint skipTarget) @trusted {
	const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) specIndex << 8);
	immutable sourceLen = state.source.length;
	const sourcePtr = state.source.ptr;
	size_t cursor = state.offset;
	while (cursor < sourceLen) {
		immutable kind = triviaTable[cast(ubyte) sourcePtr[cursor]];
		if (kind != 1) {
			if (kind == 2) {
				++state.instructionIndex;
				return StepStatus.continued;
			}
			break;
		}
		++cursor;
	}
	state.instructionIndex = (cursor < sourceLen && cast(ubyte) sourcePtr[cursor] == expectedByte)
		? state.instructionIndex + 1 : skipTarget;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execPeekByte(ref VmState state, char expectedByte, uint literalIndex) @trusted {
	if (state.offset < state.source.length && state.source.ptr[state.offset] == expectedByte) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, fp.string.slice(state.literalsSlice.ptr[literalIndex]));
	return StepStatus.failed;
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

private StepStatus execNotKeywordSet(ref VmState state, uint specIndex) @trusted {
	if (state.offset >= state.source.length) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	const spec = &state.keywordSetsPtr[specIndex];
	if (lead >= 128 || (spec.firstAsciiBits[lead >> 6] & (1UL << (lead & 63))) == 0) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	const kwLits = state.keywordLiteralsPtr + spec.literalStart;
	foreach (i; 0 .. spec.literalCount) {
		const lit = fp.string.slice(state.literalsPtr[kwLits[i]]);
		if (!fp.string.startsWith(state.source, lit, state.offset)) continue;
		if (spec.boundaryClass == parse.grammar.noTarget) return StepStatus.failed;
		immutable afterPos = state.offset + lit.length;
		if (afterPos >= state.source.length) return StepStatus.failed;
		const bSpan = &state.classesPtr[spec.boundaryClass];
		immutable afterByte = cast(ubyte) state.source.ptr[afterPos];
		if (afterByte < 128) {
			if ((bSpan.asciiBits[afterByte >> 6] & (1UL << (afterByte & 63))) == 0)
				return StepStatus.failed;
		} else {
			size_t next = afterPos;
			immutable decoded = fp.string.utf.decode(state.source, next);
			if (!decoded.valid || !matchesNonAsciiCharClass(state, bSpan, decoded.codepoint))
				return StepStatus.failed;
		}
		break;
	}
	++state.instructionIndex;
	return StepStatus.continued;
}

pragma(inline, true)
private StepStatus execMatchByteToken(ref VmState state, char expectedByte, parse.grammar.RuleId ruleId, uint literalIndex) @trusted {
	if (state.offset < state.source.length && state.source.ptr[state.offset] == expectedByte) {
		immutable start = cast(uint) state.offset;
		++state.offset;
		if (state.suppressEventsDepth == 0 && !pushDirectEvent(state, start, cast(uint) state.offset, ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafToken, 0))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, fp.string.slice(state.literalsSlice.ptr[literalIndex]));
	return StepStatus.failed;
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
	const triviaTable = state.fastTriviaTablesPtr + (cast(size_t) specIndex << 8);
	const sourcePtr = state.source.ptr;
	immutable sourceLen = state.source.length;
	immutable start = state.offset;
	size_t cursor = start;
	while (cursor < sourceLen) {
		immutable kind = triviaTable[cast(ubyte) sourcePtr[cursor]];
		if (kind != 1) {
			if (kind == 2) return FastTriviaOutcome.fallback;
			break;
		}
		++cursor;
	}
	if (cursor > start) {
		state.offset = cursor;
		if (state.suppressEventsDepth == 0) {
			if (!pushDirectEvent(state, cast(uint) start, cast(uint) cursor, state.fastTriviaSlice.ptr[specIndex].ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia))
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
private StepStatus execCallToken(ref VmState state, parse.grammar.Instruction instruction) @trusted {
	if (instruction.flags != 0 && state.offset < state.source.length && state.source.ptr[state.offset] == cast(char) instruction.flags) {
		immutable start = cast(uint) state.offset;
		++state.offset;
		if (state.suppressEventsDepth == 0 && !pushDirectEvent(state, start, cast(uint) state.offset, instruction.aux, parse.grammar.invalidToken, parse.cst.EventKind.leafToken, 0))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	if (!enterRule(state, instruction.aux, state.instructionIndex + 1)) return StepStatus.failed;
	state.instructionIndex = instruction.operand;
	return StepStatus.continued;
}

private StepStatus fallbackToTokenRule(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	if (!enterRule(state, ruleId, state.instructionIndex + 1)) return StepStatus.failed;
	state.instructionIndex = state.rulesSlice.ptr[ruleId].entryPc;
	return StepStatus.continued;
}

private StepStatus execMatchTokenPair(ref VmState state, uint specIndex) @trusted {
	const spec = &state.tokenPairsPtr[specIndex];
	immutable sourceLen = state.source.length;
	const sourcePtr = state.source.ptr;
	if (state.offset >= sourceLen) {
		noteFailureAt(state, state.offset, "character");
		return StepStatus.failed;
	}
	immutable lead = cast(ubyte) sourcePtr[state.offset];
	if (lead >= 128) return fallbackToTokenRule(state, spec.ruleId);
	if (spec.hasBailTwoBytes && lead == spec.bailFirstByte && state.offset + 1 < sourceLen && cast(ubyte) sourcePtr[state.offset + 1] == spec.bailSecondByte)
		return fallbackToTokenRule(state, spec.ruleId);
	immutable leadWord = lead >> 6;
	immutable leadBit = 1UL << (lead & 63);
	if (tokenPairKwMightMatch(spec, sourcePtr, sourceLen, state.offset, lead)) {
		immutable savedPc = state.instructionIndex;
		immutable kwStatus = execNotKeywordSet(state, spec.keywordSetIndex);
		state.instructionIndex = savedPc;
		if (kwStatus == StepStatus.failed) {
			noteFailureAt(state, state.offset, null);
			return StepStatus.failed;
		}
	}
	if ((spec.firstAsciiBits[leadWord] & leadBit) == 0) {
		noteFailureAt(state, state.offset, "character");
		return StepStatus.failed;
	}
	immutable cont0 = spec.contAsciiBits[0];
	immutable cont1 = spec.contAsciiBits[1];
	size_t cursor = state.offset + 1;
	while (cursor < sourceLen) {
		immutable character = cast(ubyte) sourcePtr[cursor];
		if (character >= 128) return fallbackToTokenRule(state, spec.ruleId);
		immutable word = character < 64 ? cont0 : cont1;
		if ((word & (1UL << (character & 63))) == 0) break;
		++cursor;
	}
	immutable start = cast(uint) state.offset;
	state.offset = cursor;
	if (state.suppressEventsDepth == 0 && !pushDirectEvent(state, start, cast(uint) cursor, spec.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafToken, 0))
		return StepStatus.failed;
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

private StepStatus execMatchLiteralToken(ref VmState state, uint literalIndex, parse.grammar.TokenKind tokenKind) @trusted {
	const literal = fp.string.slice(state.literalsSlice.ptr[literalIndex]);
	if (!fp.string.startsWith(state.source, literal, state.offset)) {
		noteFailureAt(state, state.offset, literal);
		return StepStatus.failed;
	}
	immutable start = cast(uint) state.offset;
	state.offset += literal.length;
	if (!pushEvent(state, parse.cst.ParseEvent(start, cast(uint) state.offset, parse.grammar.invalidRule, tokenKind, parse.cst.EventKind.leafToken, 0)))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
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

private StepStatus execMatchCharClassPair(ref VmState state, ushort firstClass, uint starClass) @trusted {
	if (state.offset >= state.source.length) {
		noteFailureAt(state, state.offset, "character");
		return StepStatus.failed;
	}
	const firstSpan = &state.classesPtr[firstClass];
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	size_t cursor = state.offset;
	if (lead < 128) {
		if ((firstSpan.asciiBits[lead >> 6] & (1UL << (lead & 63))) == 0) {
			noteFailureAt(state, state.offset, "character");
			return StepStatus.failed;
		}
		cursor = state.offset + 1;
	} else {
		immutable decoded = fp.string.utf.decode(state.source, cursor);
		if (!decoded.valid) {
			noteFailureAt(state, state.offset, "valid UTF-8 character");
			return StepStatus.failed;
		}
		if (!matchesNonAsciiCharClass(state, firstSpan, decoded.codepoint)) {
			noteFailureAt(state, state.offset, "character");
			return StepStatus.failed;
		}
	}
	const starSpan = &state.classesPtr[starClass];
	immutable bits0 = starSpan.asciiBits[0];
	immutable bits1 = starSpan.asciiBits[1];
	const source = state.source;
	const sourcePtr = source.ptr;
	immutable sourceLen = source.length;
	while (cursor < sourceLen) {
		immutable character = cast(ubyte) sourcePtr[cursor];
		if (character < 128) {
			immutable word = character < 64 ? bits0 : bits1;
			if ((word & (1UL << (character & 63))) == 0) break;
			++cursor;
			continue;
		}
		size_t next = cursor;
		immutable decoded = fp.string.utf.decode(source, next);
		if (!decoded.valid || !matchesNonAsciiCharClass(state, starSpan, decoded.codepoint)) break;
		cursor = next;
	}
	immutable start = state.offset;
	state.offset = cursor;
	if (state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, cast(uint) start, cast(uint) cursor))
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

private const(char)[] hookPeekCapture(void* rawState, parse.grammar.CaptureSlotId slot) @trusted {
	auto state = cast(VmState*) rawState;
	const cap = lookupCapture(*state, slot);
	if (cap is null) return null;
	return state.source[cap.first .. cap.first + cap.second];
}

private bool hookPushCapture(void* rawState, parse.grammar.CaptureSlotId slot, size_t startByte, size_t endByte) @trusted {
	auto state = cast(VmState*) rawState;
	if (startByte > endByte || endByte > state.source.length) return false;
	return pushContextNode(*state, ContextNode(cast(uint) startByte, cast(uint)(endByte - startByte), state.contextHead, cast(ushort) slot, ContextNodeKind.capture, 0));
}

private size_t hookCurrentIndent(void* rawState) @trusted {
	auto state = cast(VmState*) rawState;
	return lookupIndent(*state).col;
}

private size_t hookColumnAt(void* rawState, size_t offset) @trusted {
	auto state = cast(VmState*) rawState;
	return computeVisualColumn(*state, offset);
}

private bool hookIsFlagSet(void* rawState, parse.grammar.FlagId flag) @trusted {
	auto state = cast(VmState*) rawState;
	return lookupFlag(*state, cast(ushort) flag);
}

private StepStatus execLexicalHook(ref VmState state, uint hookIndex) @trusted {
	const hook = &state.grammar.hooks[hookIndex];
	parse.grammar.LexicalMatch matched;
	if (hook.contextCallback !is null) {
		auto view = parse.grammar.ContextHookView(&state, &hookPeekCapture, &hookPushCapture, &hookCurrentIndent, &hookColumnAt, &hookIsFlagSet);
		matched = hook.contextCallback(state.source, state.offset, cast(void*) hook.userData, view);
	} else if (hook.callback !is null) {
		matched = hook.callback(state.source, state.offset, cast(void*) hook.userData);
	}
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

private StepStatus execFailMessage(ref VmState state, uint errorIndex, ushort compactLabel) @trusted {
	state.customErrorMessage = fp.string.slice(state.grammar.customErrors[errorIndex]);
	immutable label = compactLabel == ushort.max ? parse.grammar.invalidLabel : cast(parse.grammar.LabelId) compactLabel;
	state.activeLabel = label;
	if (state.callStack.count > 0) {
		auto top = &state.callStack.items[state.callStack.count - 1];
		top.committed = true;
		if (label != parse.grammar.invalidLabel) top.commitLabel = label;
	} else if (state.choiceStack.count > 0) {
		auto choiceTop = &state.choiceStack.items[state.choiceStack.count - 1];
		choiceTop.committed = true;
		choiceTop.commitLabel = label;
	}
	return StepStatus.failed;
}

private StepStatus execScopeEnter(ref VmState state) @trusted {
	if (!pushContextNode(state, ContextNode(state.activeScopeMark, cast(uint) state.callStack.count, state.contextHead, 0, ContextNodeKind.scopeMark, 0)))
		return StepStatus.failed;
	state.activeScopeMark = state.contextHead;
	++state.instructionIndex;
	return StepStatus.continued;
}

private StepStatus execScopeExit(ref VmState state) @trusted {
	if (state.activeScopeMark > 0) {
		immutable markIdx = state.activeScopeMark - 1;
		immutable mark = state.contextArena.items[markIdx];
		state.contextHead = mark.previous;
		state.activeScopeMark = cast(ushort) mark.first;
		if (markIdx >= contextArenaFloor(state))
			state.contextArena.count = markIdx;
	}
	++state.instructionIndex;
	return StepStatus.continued;
}

private StepStatus execCaptureBegin(ref VmState state, uint slotId) @trusted {
	if (!pushContextNode(state, ContextNode(cast(uint) state.offset, cast(uint) state.callStack.count, state.contextHead, cast(ushort) slotId, ContextNodeKind.captureMark, 0)))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private StepStatus execCaptureEnd(ref VmState state, uint slotId) @trusted {
	if (state.contextHead == 0) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	immutable topIdx = state.contextHead - 1;
	const top = &state.contextArena.items[topIdx];
	if (top.kind == ContextNodeKind.captureMark && top.slot == cast(ushort) slotId) {
		immutable start = top.first;
		immutable size = cast(uint)(state.offset >= start ? state.offset - start : 0);
		immutable node = ContextNode(start, size, top.previous, cast(ushort) slotId, ContextNodeKind.capture, 0);
		if (topIdx >= contextArenaFloor(state) && topIdx + 1 == state.contextArena.count) {
			state.contextArena.items[topIdx] = node;
		} else if (!pushContextNode(state, node)) {
			return StepStatus.failed;
		}
		++state.instructionIndex;
		return StepStatus.continued;
	}
	uint skip = 0;
	uint start = cast(uint) state.offset;
	ushort cursor = state.contextHead;
	while (cursor > 0) {
		const item = &state.contextArena.items[cursor - 1];
		if (item.kind == ContextNodeKind.capture && item.slot == cast(ushort) slotId && item.extra != 0) {
			++skip;
		} else if (item.kind == ContextNodeKind.captureMark && item.slot == cast(ushort) slotId) {
			if (skip == 0) {
				start = item.first;
				break;
			}
			--skip;
		}
		cursor = item.previous;
	}
	immutable size = cast(uint)(state.offset >= start ? state.offset - start : 0);
	if (!pushContextNode(state, ContextNode(start, size, state.contextHead, cast(ushort) slotId, ContextNodeKind.capture, 1)))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private const(ContextNode)* lookupCapture(ref const VmState state, uint slotId) @trusted {
	ushort cursor = state.contextHead;
	while (cursor > 0) {
		const item = &state.contextArena.items[cursor - 1];
		if (item.kind == ContextNodeKind.capture && item.slot == cast(ushort) slotId)
			return item;
		cursor = item.previous;
	}
	return null;
}

pragma(inline, true)
private bool bytesEqualMode(char left, char right, bool caseInsensitive) {
	if (left == right) return true;
	if (!caseInsensitive) return false;
	return fp.string.ascii.toLower(left) == fp.string.ascii.toLower(right);
}

private bool sliceEqualMode(const(char)[] left, const(char)[] right, bool caseInsensitive) {
	if (left.length != right.length) return false;
	if (!caseInsensitive) return fp.string.equal(left, right);
	foreach (i; 0 .. left.length) {
		if (!bytesEqualMode(left[i], right[i], true)) return false;
	}
	return true;
}

private StepStatus execMatchBackref(ref VmState state, uint slotId, ubyte mode) @trusted {
	const cap = lookupCapture(state, slotId);
	if (cap is null) {
		noteFailureAt(state, state.offset, "captured delimiter");
		return StepStatus.failed;
	}
	const expected = state.source[cap.first .. cap.first + cap.second];
	immutable ci = mode == parse.grammar.BackrefMode.caseInsensitive;
	if (state.offset + expected.length > state.source.length || !sliceEqualMode(state.source[state.offset .. state.offset + expected.length], expected, ci)) {
		noteFailureAt(state, state.offset, expected);
		return StepStatus.failed;
	}
	immutable start = cast(uint) state.offset;
	state.offset += expected.length;
	if (expected.length > 0 && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private size_t scanBackrefExactRun(const(char)[] source, size_t start, const(char)[] needle, char guard, bool ci) @trusted {
	immutable sourceLen = source.length;
	const sourcePtr = source.ptr;
	bool allGuard = true;
	foreach (character; needle) {
		if (!bytesEqualMode(character, guard, ci)) {
			allGuard = false;
			break;
		}
	}
	size_t cursor = start;
	if (allGuard) {
		while (cursor < sourceLen) {
			if (bytesEqualMode(sourcePtr[cursor], guard, ci)) {
				size_t runEnd = cursor + 1;
				while (runEnd < sourceLen && bytesEqualMode(sourcePtr[runEnd], guard, ci)) ++runEnd;
				if (runEnd - cursor == needle.length) break;
				cursor = runEnd;
			} else {
				++cursor;
			}
		}
		return cursor;
	}
	while (cursor < sourceLen) {
		if (cursor + needle.length <= sourceLen && sliceEqualMode(source[cursor .. cursor + needle.length], needle, ci)) {
			if (cursor + needle.length >= sourceLen || !bytesEqualMode(sourcePtr[cursor + needle.length], guard, ci))
				break;
		}
		if (bytesEqualMode(sourcePtr[cursor], guard, ci)) {
			while (cursor < sourceLen && bytesEqualMode(sourcePtr[cursor], guard, ci)) ++cursor;
		} else if (cast(ubyte) sourcePtr[cursor] < 128) {
			++cursor;
		} else {
			size_t next = cursor;
			immutable dec = fp.string.utf.decode(source, next);
			cursor = dec.valid ? next : cursor + 1;
		}
	}
	return cursor;
}

private StepStatus execScanUntilBackref(ref VmState state, uint slotId, ushort guardAux, ubyte flags) @trusted {
	const cap = lookupCapture(state, slotId);
	immutable start = state.offset;
	immutable sourceLen = state.source.length;
	const sourcePtr = state.source.ptr;
	size_t cursor = start;
	if (cap is null) {
		cursor = sourceLen;
	} else {
		const needle = state.source[cap.first .. cap.first + cap.second];
		immutable exactRun = (flags & 1) != 0;
		immutable ci = (flags & 2) != 0;
		immutable guard = cast(char)(guardAux & 0xFF);
		if (needle.length == 0) {
			if (exactRun) {
				while (cursor < sourceLen && bytesEqualMode(sourcePtr[cursor], guard, ci)) ++cursor;
			}
		} else if (exactRun) {
			cursor = scanBackrefExactRun(state.source, start, needle, guard, ci);
		} else {
			immutable first = needle[0];
			immutable firstAscii = cast(ubyte) first < 128;
			while (cursor < sourceLen) {
				if (cursor + needle.length <= sourceLen && bytesEqualMode(sourcePtr[cursor], first, ci && firstAscii) && sliceEqualMode(state.source[cursor .. cursor + needle.length], needle, ci))
					break;
				if (firstAscii || cast(ubyte) sourcePtr[cursor] < 128) {
					++cursor;
				} else {
					size_t next = cursor;
					immutable dec = fp.string.utf.decode(state.source, next);
					cursor = dec.valid ? next : cursor + 1;
				}
			}
		}
	}
	state.offset = cursor;
	if (cursor > start && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, cast(uint) start, cast(uint) cursor))
		return StepStatus.failed;
	++state.instructionIndex;
	return StepStatus.continued;
}

private size_t computeVisualColumn(ref VmState state, size_t offset) @trusted {
	immutable clamped = offset <= state.source.length ? offset : state.source.length;
	const sourcePtr = state.source.ptr;
	size_t lineStart = 0;
	if (clamped >= state.cachedLineStart && clamped <= state.cachedLineEnd && state.cachedLineEnd > 0) {
		lineStart = state.cachedLineStart;
	} else {
		size_t scan = clamped;
		while (scan > 0 && sourcePtr[scan - 1] != '\n') --scan;
		lineStart = scan;
		size_t lineEnd = clamped;
		while (lineEnd < state.source.length && sourcePtr[lineEnd] != '\n') ++lineEnd;
		state.cachedLineStart = lineStart;
		state.cachedLineEnd = lineEnd;
	}
	const policy = state.grammar.indentPolicy;
	immutable tabW = policy.tabWidth == 0 ? 4 : cast(size_t) policy.tabWidth;
	size_t col = 0;
	size_t i = lineStart;
	while (i < clamped) {
		immutable character = sourcePtr[i];
		if (character == '\t') {
			if (policy.tabs == parse.grammar.TabPolicy.reject) return fp.pointer.notFound;
			col = policy.tabs == parse.grammar.TabPolicy.spaces ? col + 1 : ((col / tabW) + 1) * tabW;
			++i;
		} else if (cast(ubyte) character < 128) {
			++col;
			++i;
		} else {
			size_t next = i;
			immutable dec = fp.string.utf.decode(state.source, next);
			i = dec.valid ? next : i + 1;
			++col;
		}
	}
	return col;
}

private struct IndentLookup {
	size_t col = 0;
	bool found = false;
}

private IndentLookup lookupIndent(ref const VmState state) @trusted {
	ushort cursor = state.contextHead;
	while (cursor > 0) {
		const item = &state.contextArena.items[cursor - 1];
		if (item.kind == ContextNodeKind.indent)
			return IndentLookup(item.first, true);
		cursor = item.previous;
	}
	return IndentLookup(0, false);
}

private bool lookupFlag(ref const VmState state, ushort flagId) @trusted {
	ushort cursor = state.contextHead;
	while (cursor > 0) {
		const item = &state.contextArena.items[cursor - 1];
		if (item.kind == ContextNodeKind.flag && item.slot == flagId)
			return item.first != 0;
		cursor = item.previous;
	}
	return false;
}

private StepStatus execColumnCheck(ref VmState state, parse.grammar.LayoutOpKind opKind) @trusted {
	immutable top = lookupIndent(state);
	if (opKind == parse.grammar.LayoutOpKind.checkLt) {
		if (!top.found) return StepStatus.failed;
		immutable atEofDedent = state.offset >= state.source.length && top.col > 0;
		immutable col = computeVisualColumn(state, state.offset);
		if (!atEofDedent && (col == fp.pointer.notFound || col >= top.col)) {
			noteFailureAt(state, state.offset, "dedent");
			return StepStatus.failed;
		}
		++state.instructionIndex;
		return StepStatus.continued;
	}
	immutable col = computeVisualColumn(state, state.offset);
	bool matched = false;
	const(char)[] expected = "indentation";
	if (opKind == parse.grammar.LayoutOpKind.checkSame) {
		matched = col != fp.pointer.notFound && col == top.col;
		expected = "matching indentation";
	} else if (opKind == parse.grammar.LayoutOpKind.checkMore) {
		matched = col != fp.pointer.notFound && col > top.col;
		expected = "greater indentation";
	} else {
		matched = col != fp.pointer.notFound && col >= top.col;
		expected = "at least current indentation";
	}
	if (!matched) {
		noteFailureAt(state, state.offset, expected);
		return StepStatus.failed;
	}
	++state.instructionIndex;
	return StepStatus.continued;
}

private StepStatus execLayoutOp(ref VmState state, parse.grammar.LayoutOpKind opKind, uint flagOperand) @trusted {
	final switch (opKind) {
		case parse.grammar.LayoutOpKind.sol:
			if (state.offset == 0 || state.source.ptr[state.offset - 1] == '\n') {
				++state.instructionIndex;
				return StepStatus.continued;
			}
			noteFailureAt(state, state.offset, "start of line");
			return StepStatus.failed;
		case parse.grammar.LayoutOpKind.alignCol:
			immutable col = computeVisualColumn(state, state.offset);
			if (col == fp.pointer.notFound) {
				noteFailureAt(state, state.offset, "valid indentation");
				return StepStatus.failed;
			}
			if (!pushContextNode(state, ContextNode(cast(uint) col, 0, state.contextHead, 0, ContextNodeKind.indent, 0)))
				return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.LayoutOpKind.indentMore:
			immutable col = computeVisualColumn(state, state.offset);
			if (col == fp.pointer.notFound || col <= lookupIndent(state).col) {
				noteFailureAt(state, state.offset, "indented block");
				return StepStatus.failed;
			}
			if (!pushContextNode(state, ContextNode(cast(uint) col, 0, state.contextHead, 0, ContextNodeKind.indent, 0)))
				return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.LayoutOpKind.checkSame:
		case parse.grammar.LayoutOpKind.checkMore:
		case parse.grammar.LayoutOpKind.checkGe:
		case parse.grammar.LayoutOpKind.checkLt:
			return execColumnCheck(state, opKind);
		case parse.grammar.LayoutOpKind.setFlag:
			if (!pushContextNode(state, ContextNode(1, 0, state.contextHead, cast(ushort) flagOperand, ContextNodeKind.flag, 0)))
				return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.LayoutOpKind.clearFlag:
			if (!pushContextNode(state, ContextNode(0, 0, state.contextHead, cast(ushort) flagOperand, ContextNodeKind.flag, 0)))
				return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.LayoutOpKind.checkFlag:
			if (!lookupFlag(state, cast(ushort) flagOperand)) return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
		case parse.grammar.LayoutOpKind.checkNotFlag:
			if (lookupFlag(state, cast(ushort) flagOperand)) return StepStatus.failed;
			++state.instructionIndex;
			return StepStatus.continued;
	}
}

private StepStatus execFieldBegin(ref VmState state, uint fieldId) @trusted {
	if (!pushContextNode(state, ContextNode(cast(uint) state.events.count, cast(uint) state.callStack.count, state.contextHead, cast(ushort) fieldId, ContextNodeKind.fieldMark, 0)))
		return StepStatus.failed;
	state.eventCoalesceFloor = cast(uint) state.events.count;
	++state.instructionIndex;
	return StepStatus.continued;
}

private struct FieldMarkPop {
	size_t startEvent = 0;
	bool ok = true;
}

private FieldMarkPop popFieldMarkStart(ref VmState state, uint fieldId) @trusted {
	if (state.contextHead == 0) return FieldMarkPop(state.events.count, true);
	immutable topIdx = state.contextHead - 1;
	const top = &state.contextArena.items[topIdx];
	if (top.kind == ContextNodeKind.fieldMark && top.slot == cast(ushort) fieldId) {
		immutable startEvent = top.first;
		state.contextHead = top.previous;
		if (topIdx >= contextArenaFloor(state) && topIdx + 1 == state.contextArena.count)
			state.contextArena.count = topIdx;
		return FieldMarkPop(startEvent, true);
	}
	uint skip = 0;
	size_t startEvent = state.events.count;
	ushort cursor = state.contextHead;
	while (cursor > 0) {
		const item = &state.contextArena.items[cursor - 1];
		if (item.kind == ContextNodeKind.fieldClose && item.slot == cast(ushort) fieldId) {
			++skip;
		} else if (item.kind == ContextNodeKind.fieldMark && item.slot == cast(ushort) fieldId) {
			if (skip == 0) {
				startEvent = item.first;
				break;
			}
			--skip;
		}
		cursor = item.previous;
	}
	immutable pushed = pushContextNode(state, ContextNode(0, 0, state.contextHead, cast(ushort) fieldId, ContextNodeKind.fieldClose, 0));
	return FieldMarkPop(startEvent, pushed);
}

private struct FieldSpanSummary {
	size_t topItems = 0;
	size_t targetIdx = fp.pointer.notFound;
	bool targetIsLeaf = false;
	bool targetMarked = false;
}

private FieldSpanSummary inspectFieldEvents(ref const VmState state, size_t startEvent) @trusted {
	FieldSpanSummary summary;
	size_t depth = 0;
	foreach (i; startEvent .. state.events.count) {
		immutable k = state.events.items[i].kind;
		if (k == parse.cst.EventKind.openNode) {
			if (depth == 0) ++summary.topItems;
			++depth;
		} else if (k == parse.cst.EventKind.closeNode) {
			if (depth > 0) --depth;
			if (depth == 0) {
				summary.targetIdx = i;
				summary.targetIsLeaf = false;
			}
		} else if (depth == 0) {
			if (k == parse.cst.EventKind.entityToken) {
				++summary.topItems;
				summary.targetIdx = i;
				summary.targetIsLeaf = false;
			} else if (k == parse.cst.EventKind.leafToken) {
				++summary.topItems;
				summary.targetIdx = i;
				summary.targetIsLeaf = true;
			} else if (k == parse.cst.EventKind.fieldMark) {
				if (summary.topItems == 1 && i == summary.targetIdx + 1) summary.targetMarked = true;
			} else if (k == parse.cst.EventKind.leafError || k == parse.cst.EventKind.leafMissing) {
				++summary.topItems;
				summary.targetIdx = i;
				summary.targetIsLeaf = false;
			}
		}
	}
	return summary;
}

private StepStatus execFieldEnd(ref VmState state, uint fieldId) @trusted {
	immutable popped = popFieldMarkStart(state, fieldId);
	if (!popped.ok) return StepStatus.failed;
	immutable startEvent = popped.startEvent;
	if (state.suppressEventsDepth > 0 || state.events.count <= startEvent) {
		++state.instructionIndex;
		return StepStatus.continued;
	}
	immutable summary = inspectFieldEvents(state, startEvent);
	immutable markEvent = parse.cst.ParseEvent(0, 0, parse.grammar.invalidRule, cast(parse.grammar.TokenKind) fieldId, parse.cst.EventKind.fieldMark, 0);
	if (summary.topItems == 1 && summary.targetIdx != fp.pointer.notFound && !summary.targetMarked && (summary.targetIsLeaf || state.events.items[summary.targetIdx].kind == parse.cst.EventKind.closeNode || state.events.items[summary.targetIdx].kind == parse.cst.EventKind.entityToken)) {
		if (summary.targetIsLeaf) state.events.items[summary.targetIdx].kind = parse.cst.EventKind.entityToken;
		if (summary.targetIdx + 1 == state.events.count) {
			if (!pushDirectEvent(state, 0, 0, parse.grammar.invalidRule, cast(parse.grammar.TokenKind) fieldId, parse.cst.EventKind.fieldMark, 0))
				return StepStatus.failed;
		} else if (!insertEventAt(state, summary.targetIdx + 1, markEvent)) {
			return StepStatus.failed;
		}
	} else {
		immutable spanStart = state.events.items[startEvent].startByte;
		immutable spanEnd = state.events.items[state.events.count - 1].endByte;
		if (!insertEventAt(state, startEvent, parse.cst.ParseEvent(spanStart, spanEnd, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0)))
			return StepStatus.failed;
		if (!pushDirectEvent(state, spanStart, spanEnd, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0))
			return StepStatus.failed;
		if (!pushDirectEvent(state, 0, 0, parse.grammar.invalidRule, cast(parse.grammar.TokenKind) fieldId, parse.cst.EventKind.fieldMark, 0))
			return StepStatus.failed;
	}
	state.eventCoalesceFloor = cast(uint) state.events.count;
	++state.instructionIndex;
	return StepStatus.continued;
}

private bool isWordBoundaryAfter(ref const VmState state, uint boundaryClass, size_t afterPos) @trusted {
	if (boundaryClass == parse.grammar.noTarget || afterPos >= state.source.length) return true;
	const bSpan = &state.classesPtr[boundaryClass];
	immutable afterByte = cast(ubyte) state.source.ptr[afterPos];
	if (afterByte < 128)
		return (bSpan.asciiBits[afterByte >> 6] & (1UL << (afterByte & 63))) == 0;
	size_t next = afterPos;
	immutable decoded = fp.string.utf.decode(state.source, next);
	return !decoded.valid || !matchesNonAsciiCharClass(state, bSpan, decoded.codepoint);
}

private StepStatus execMatchKeywordSet(ref VmState state, uint specIndex) @trusted {
	if (state.offset >= state.source.length) {
		noteFailureAt(state, state.offset, "keyword");
		return StepStatus.failed;
	}
	const spec = &state.keywordSetsPtr[specIndex];
	immutable lead = cast(ubyte) state.source.ptr[state.offset];
	if (lead < 128 && (spec.firstAsciiBits[lead >> 6] & (1UL << (lead & 63))) == 0) {
		noteFailureAt(state, state.offset, "keyword");
		return StepStatus.failed;
	}
	const kwLits = state.keywordLiteralsPtr + spec.literalStart;
	foreach (i; 0 .. spec.literalCount) {
		const lit = fp.string.slice(state.literalsPtr[kwLits[i]]);
		if (!fp.string.startsWith(state.source, lit, state.offset)) continue;
		if (!isWordBoundaryAfter(state, spec.boundaryClass, state.offset + lit.length)) continue;
		immutable start = cast(uint) state.offset;
		state.offset += lit.length;
		if (lit.length > 0 && state.suppressEventsDepth == 0 && !pushRawLeafEvent(state, start, cast(uint) state.offset))
			return StepStatus.failed;
		++state.instructionIndex;
		return StepStatus.continued;
	}
	noteFailureAt(state, state.offset, "keyword");
	return StepStatus.failed;
}

pragma(inline, true)
private StepStatus execChoice(ref VmState state, uint failPc, bool isNegative) @trusted {
	if (state.choiceStack.count >= maxChoiceDepth) return StepStatus.failed;
	auto frame = fastAlloc(state.choiceStack);
	if (frame is null) {
		state.allocationFailed = true;
		return StepStatus.failed;
	}
	immutable evCount = cast(uint) state.events.count;
	frame.failPc = failPc;
	frame.savedOffset = cast(uint) state.offset;
	frame.savedEvents = evCount;
	frame.commitLabel = parse.grammar.invalidLabel;
	frame.savedCallDepth = cast(ushort) state.callStack.count;
	frame.savedRecoverDepth = cast(ushort) state.recoverStack.count;
	frame.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
	frame.savedNotDepth = cast(ushort) state.notLookaheadDepth;
	frame.committed = false;
	frame.savedRawLeafKind = state.rawLeafKind;
	frame.savedContextHead = state.contextHead;
	frame.savedContextCount = cast(ushort) state.contextArena.count;
	frame.savedScopeMark = state.activeScopeMark;
	state.eventCoalesceFloor = evCount;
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
		syncCoalesceFloor(state);
		state.instructionIndex = exitPc;
		return StepStatus.continued;
	}
	immutable evCount = cast(uint) state.events.count;
	top.savedOffset = cast(uint) state.offset;
	top.savedEvents = evCount;
	top.savedCallDepth = cast(ushort) state.callStack.count;
	top.savedRecoverDepth = cast(ushort) state.recoverStack.count;
	top.savedSuppressDepth = cast(ushort) state.suppressEventsDepth;
	top.savedNotDepth = cast(ushort) state.notLookaheadDepth;
	top.savedRawLeafKind = state.rawLeafKind;
	top.savedContextHead = state.contextHead;
	top.savedContextCount = cast(ushort) state.contextArena.count;
	top.savedScopeMark = state.activeScopeMark;
	state.eventCoalesceFloor = evCount;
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
	state.rawLeafKind = top.savedRawLeafKind;
	state.events.count = top.savedEvents;
	state.callStack.count = top.savedCallDepth;
	state.recoverStack.count = top.savedRecoverDepth;
	state.contextHead = top.savedContextHead;
	state.contextArena.count = top.savedContextCount;
	state.activeScopeMark = top.savedScopeMark;
	syncCoalesceFloor(state);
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

private struct ContextMark {
	ushort head;
	ushort count;
	ushort scopeMark;
	ushort reclaimFloor;
}

pragma(inline, true)
private ContextMark saveContextMark(ref VmState state) @trusted {
	immutable prevFloor = state.contextReclaimFloor;
	immutable count = cast(ushort) state.contextArena.count;
	if (count > state.contextReclaimFloor) state.contextReclaimFloor = count;
	return ContextMark(state.contextHead, count, state.activeScopeMark, prevFloor);
}

pragma(inline, true)
private void restoreContextMark(ref VmState state, const ContextMark mark) @trusted {
	state.contextHead = mark.head;
	state.contextArena.count = mark.count;
	state.activeScopeMark = mark.scopeMark;
	state.contextReclaimFloor = mark.reclaimFloor;
}

private bool runNestedRule(ref VmState state, parse.grammar.RuleId ruleId) @trusted {
	immutable savedPc = state.instructionIndex;
	immutable baseCallDepth = state.callStack.count;
	immutable baseChoiceDepth = state.choiceStack.count;
	immutable baseRecoverDepth = state.recoverStack.count;
	immutable savedOffset = state.offset;
	immutable savedEvents = state.events.count;
	immutable savedSuppress = state.suppressEventsDepth;
	immutable savedRawKind = state.rawLeafKind;
	immutable savedCtx = saveContextMark(state);
	const codePtr = state.codeSlice.ptr;
	immutable sentinel = cast(uint) state.codeSlice.length;

	if (!enterRule(state, ruleId, sentinel)) {
		state.contextReclaimFloor = savedCtx.reclaimFloor;
		return false;
	}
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
				state.rawLeafKind = savedRawKind;
				state.events.count = savedEvents;
				state.callStack.count = baseCallDepth;
				state.choiceStack.count = baseChoiceDepth;
				state.recoverStack.count = baseRecoverDepth;
				restoreContextMark(state, savedCtx);
				syncCoalesceFloor(state);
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
		state.rawLeafKind = savedRawKind;
		state.events.count = savedEvents;
		state.callStack.count = baseCallDepth;
		state.choiceStack.count = baseChoiceDepth;
		state.recoverStack.count = baseRecoverDepth;
		restoreContextMark(state, savedCtx);
		syncCoalesceFloor(state);
	} else {
		state.contextReclaimFloor = savedCtx.reclaimFloor;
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
	immutable savedRawKind = state.rawLeafKind;
	immutable savedCtx = saveContextMark(state);
	const codePtr = state.codeSlice.ptr;
	immutable sentinel = cast(uint) state.codeSlice.length;

	state.instructionIndex = entryPc;
	while (state.instructionIndex < sentinel && !state.allocationFailed) {
		if (state.stepsExecuted >= state.options.maxSteps) break;
		++state.stepsExecuted;
		immutable instruction = codePtr[state.instructionIndex];
		if (instruction.opcode == parse.grammar.OpCode.ret && state.callStack.count == baseCallDepth) {
			state.contextReclaimFloor = savedCtx.reclaimFloor;
			state.instructionIndex = savedPc;
			return true;
		}
		immutable status = stepInstruction(state, instruction);
		if (status == StepStatus.halted) break;
		if (status == StepStatus.failed) {
			if (!backtrackWithin(state, baseChoiceDepth)) {
				state.offset = savedOffset;
				state.suppressEventsDepth = savedSuppress;
				state.rawLeafKind = savedRawKind;
				state.events.count = savedEvents;
				state.callStack.count = baseCallDepth;
				state.choiceStack.count = baseChoiceDepth;
				restoreContextMark(state, savedCtx);
				syncCoalesceFloor(state);
				state.instructionIndex = savedPc;
				return false;
			}
		}
	}
	state.offset = savedOffset;
	state.suppressEventsDepth = savedSuppress;
	state.rawLeafKind = savedRawKind;
	state.events.count = savedEvents;
	state.callStack.count = baseCallDepth;
	state.choiceStack.count = baseChoiceDepth;
	restoreContextMark(state, savedCtx);
	syncCoalesceFloor(state);
	state.instructionIndex = savedPc;
	return false;
}

pragma(inline, true)
private bool backtrackWithin(ref VmState state, size_t floorDepth) @trusted {
	if (state.choiceStack.count <= floorDepth) return false;
	immutable top = state.choiceStack.items[--state.choiceStack.count];
	if (top.committed) {
		syncCoalesceFloor(state);
		return false;
	}
	state.offset = top.savedOffset;
	state.suppressEventsDepth = top.savedSuppressDepth;
	state.rawLeafKind = top.savedRawLeafKind;
	state.events.count = top.savedEvents;
	state.callStack.count = top.savedCallDepth;
	state.recoverStack.count = top.savedRecoverDepth;
	state.contextHead = top.savedContextHead;
	state.contextArena.count = top.savedContextCount;
	state.activeScopeMark = top.savedScopeMark;
	syncCoalesceFloor(state);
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
		immutable opMarkCtx = saveContextMark(state);
		if (matchPrattOperator(state, *entry)) {
			state.contextReclaimFloor = opMarkCtx.reclaimFloor;
			return spec.operatorStart + i;
		}
		state.offset = opMarkOffset;
		state.events.count = opMarkEvents;
		restoreContextMark(state, opMarkCtx);
	}
	return fp.pointer.notFound;
}

private bool parsePrattPrefixOrAtom(ref VmState state, uint prattIndex, ref const parse.grammar.PrattSpec spec, size_t exprStart, size_t eventStart, const ContextMark exprCtx, size_t depth) @trusted {
	foreach (i; 0 .. spec.operatorCount) {
		const entry = &state.grammar.prattOperators[spec.operatorStart + i];
		if (entry.kind != parse.grammar.OperatorKind.prefix) continue;
		immutable opMarkOffset = state.offset;
		immutable opMarkEvents = state.events.count;
		immutable opMarkCtx = saveContextMark(state);
		if (!matchPrattOperator(state, *entry)) {
			state.offset = opMarkOffset;
			state.events.count = opMarkEvents;
			restoreContextMark(state, opMarkCtx);
			continue;
		}
		state.contextReclaimFloor = opMarkCtx.reclaimFloor;
		skipPrattTrivia(state, spec.triviaRule);
		if (!parsePrattExpr(state, prattIndex, entry.rightPower, depth + 1)) {
			state.offset = exprStart;
			state.events.count = eventStart;
			restoreContextMark(state, exprCtx);
			return false;
		}
		if (!insertEventAt(state, eventStart, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, entry.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0)))
			return false;
		return pushEvent(state, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, entry.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0));
	}
	return runNestedRule(state, spec.atomRule);
}

// bounded: depth is capped at `maxCallDepth`
private bool parsePrattExpr(ref VmState state, uint prattIndex, ubyte minPower, size_t depth) @trusted {
	if (depth >= maxCallDepth) return false;
	const spec = state.grammar.prattSpecs[prattIndex];
	immutable exprStart = state.offset;
	immutable eventStart = state.events.count;
	immutable exprCtx = saveContextMark(state);

	if (!parsePrattPrefixOrAtom(state, prattIndex, spec, exprStart, eventStart, exprCtx, depth)) {
		state.contextReclaimFloor = exprCtx.reclaimFloor;
		return false;
	}

	bool lastWasNonAssoc = false;
	ubyte lastNonAssocPower = 0;
	while (!state.allocationFailed) {
		immutable beforeTriviaOffset = state.offset;
		immutable beforeTriviaEvents = state.events.count;
		immutable loopCtx = saveContextMark(state);
		skipPrattTrivia(state, spec.triviaRule);

		immutable chosen = matchPrattContinuation(state, spec);
		if (chosen == fp.pointer.notFound || state.grammar.prattOperators[chosen].leftPower < minPower) {
			state.offset = beforeTriviaOffset;
			state.events.count = beforeTriviaEvents;
			restoreContextMark(state, loopCtx);
			break;
		}
		const chosenOp = &state.grammar.prattOperators[chosen];
		if (lastWasNonAssoc && chosenOp.kind == parse.grammar.OperatorKind.infixNonAssoc && chosenOp.leftPower == lastNonAssocPower) {
			recordFailureSite(state, "parentheses around non-associative operator");
			state.offset = exprStart;
			state.events.count = eventStart;
			restoreContextMark(state, exprCtx);
			return false;
		}
		if (chosenOp.kind != parse.grammar.OperatorKind.postfix) {
			skipPrattTrivia(state, spec.triviaRule);
			if (!parsePrattExpr(state, prattIndex, chosenOp.rightPower, depth + 1)) {
				state.offset = beforeTriviaOffset;
				state.events.count = beforeTriviaEvents;
				restoreContextMark(state, loopCtx);
				break;
			}
		}
		state.contextReclaimFloor = loopCtx.reclaimFloor;
		if (!insertEventAt(state, eventStart, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, chosenOp.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.openNode, 0))) {
			state.contextReclaimFloor = exprCtx.reclaimFloor;
			return false;
		}
		if (!pushEvent(state, parse.cst.ParseEvent(cast(uint) exprStart, cast(uint) state.offset, chosenOp.resultRuleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, 0))) {
			state.contextReclaimFloor = exprCtx.reclaimFloor;
			return false;
		}
		lastWasNonAssoc = chosenOp.kind == parse.grammar.OperatorKind.infixNonAssoc;
		lastNonAssocPower = chosenOp.leftPower;
	}
	state.contextReclaimFloor = exprCtx.reclaimFloor;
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
	immutable isLabeled = state.activeLabel != parse.grammar.invalidLabel || state.customErrorMessage.length > 0;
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
	if (state.choiceStack.count > 0 && state.activeLabel == parse.grammar.invalidLabel && state.customErrorMessage.length == 0) {
		const top = &state.choiceStack.items[state.choiceStack.count - 1];
		if (!top.committed && findCommittedCallAbove(state, top.savedCallDepth) == fp.pointer.notFound) {
			--state.choiceStack.count;
			state.offset = top.savedOffset;
			state.suppressEventsDepth = top.savedSuppressDepth;
			state.notLookaheadDepth = top.savedNotDepth;
			state.rawLeafKind = top.savedRawLeafKind;
			state.events.count = top.savedEvents;
			state.callStack.count = top.savedCallDepth;
			state.recoverStack.count = top.savedRecoverDepth;
			state.contextHead = top.savedContextHead;
			state.contextArena.count = top.savedContextCount;
			state.activeScopeMark = top.savedScopeMark;
			syncCoalesceFloor(state);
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
		state.rawLeafKind = frame.savedRawLeafKind;
		unwindContextToCallDepth(state, state.callStack.count);
		syncCoalesceFloor(state);
		foreach (i; 0 .. fp.dynarray.size(prodEvents))
			cast(void) fastPush(state.events, prodEvents[i]);
		state.offset = match.endOffset;
		recordDiagnostic(state, match.diagnostic);
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
		state.activeLabel = parse.grammar.invalidLabel;
		state.customErrorMessage = null;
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
	if (instruction.opcode == parse.grammar.OpCode.matchLiteral || instruction.opcode == parse.grammar.OpCode.matchLiteralToken || instruction.opcode == parse.grammar.OpCode.matchByte || instruction.opcode == parse.grammar.OpCode.matchTwoBytes || instruction.opcode == parse.grammar.OpCode.matchByteToken)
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
		state.customErrorMessage = null;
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
			state.customErrorMessage = null;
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
			state.customErrorMessage = null;
			state.lastFailOffset = size_t.max;
			state.lastFailExpected = null;
			return true;
		}
	}
	return false;
}

private bool probeContinuation(ref const VmState state, uint startPc, size_t startOffset) @trusted {
	VmInlineBuffers buffers = void;
	VmState probe;
	scope(exit) freeVmState(probe);
	ParseOptions probeOptions;
	probeOptions.maxSteps = maxRepairProbeSteps;
	probeOptions.repair = RepairPolicy.disabled;
	initVmState(probe, buffers, state.grammar, state.source, probeOptions, true);
	probe.instructionIndex = startPc;
	probe.offset = startOffset;
	foreach (i; 0 .. state.callStack.count)
		if (!fastPush(probe.callStack, state.callStack.items[i])) return false;
	foreach (i; 0 .. state.choiceStack.count)
		if (!fastPush(probe.choiceStack, state.choiceStack.items[i])) return false;
	foreach (i; 0 .. state.contextArena.count)
		if (!fastPush(probe.contextArena, state.contextArena.items[i])) return false;
	probe.contextHead = state.contextHead;
	probe.activeScopeMark = state.activeScopeMark;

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
		state.rawLeafKind = handler.savedRawLeafKind;
		state.choiceStack.count = handler.savedChoiceDepth;
		state.contextHead = handler.savedContextHead;
		state.contextArena.count = handler.savedContextCount;
		state.activeScopeMark = handler.savedScopeMark;
		syncCoalesceFloor(state);
		state.activeLabel = parse.grammar.invalidLabel;
		state.customErrorMessage = null;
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
	state.rawLeafKind = frame.savedRawLeafKind;
	state.choiceStack.count = frame.choiceBase;
	state.recoverStack.count = frame.recoverBase;
	unwindContextToCallDepth(state, state.callStack.count);
	syncCoalesceFloor(state);

	const rule = &state.rulesSlice.ptr[frame.ruleId];
	if (!frame.emittedOpen && (rule.role == parse.grammar.RuleRole.token || rule.isLeafTrivia) && frame.savedSuppressDepth == 0 && state.offset > frame.startOffset)
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.leafError, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	execSyncToFollow(state, frame.ruleId);
	if (frame.emittedOpen)
		cast(void) pushEvent(state, parse.cst.ParseEvent(cast(uint) frame.startOffset, cast(uint) state.offset, frame.ruleId, parse.grammar.invalidToken, parse.cst.EventKind.closeNode, parse.cst.NodeFlag.hasError | parse.cst.NodeFlag.recovered));
	state.activeLabel = parse.grammar.invalidLabel;
	state.customErrorMessage = null;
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

private bool applyTopLevelErrorProduction(ref VmState state, parse.grammar.RuleId startRule, ref fp.dynarray.DynamicArray!CallFrame savedCalls, size_t keepDepth, size_t attemptOffset, bool resetFrame) @trusted {
	auto context = buildFailureContext(state);
	context.ruleStartOffset = attemptOffset;
	fp.dynarray.DynamicArray!(parse.cst.ParseEvent) prodEvents;
	scope(exit) fp.dynarray.free(prodEvents);
	auto match = state.options.advisor.tryErrorProduction(state.options.advisor.userData, *state.grammar, state.source, context, prodEvents);
	if (!match.matched) return false;

	foreach (i; 0 .. keepDepth)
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
		immutable callCount = fp.dynarray.size(savedCalls);
		if (applyTopLevelErrorProduction(state, startRule, savedCalls, callCount, savedOffset, false)) return;
		size_t lastTried = savedOffset;
		foreach_reverse (i; 0 .. callCount) {
			immutable frameStart = savedCalls[i].startOffset;
			if (frameStart < lastTried && savedCalls[i].emittedOpen) {
				lastTried = frameStart;
				if (applyTopLevelErrorProduction(state, startRule, savedCalls, i + 1, frameStart, true)) return;
			}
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
	if (state.customErrorMessage.length > 0) {
		if (fp.string.append(message, state.customErrorMessage)) info.message = message;
		else fp.string.free(message);
		state.customErrorMessage = null;
	} else if (context.expectedText.length > 0) {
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
		"@skipped\n" ~
		"ws <- ([ \\t\\r\\n] / comment)*\n" ~
		"@skipped\n" ~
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
		"fnDecl <- 'fn' ![a-zA-Z0-9_] ws ident ','? ws ('->' ws ident)?\n" ~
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
		"@skipped\n" ~
		"ws <- ([ \\t\\u00A0] / blockComment)*\n" ~
		"@skipped\n" ~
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
		"@skipped\n" ~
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

	// Unterminated @skipped comment committing `^stmt_err` flushes consumed bytes losslessly on unwind.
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

@system unittest {
	// New fused VM opcodes (`matchCharClassPair`, `notKeywordSet`, `matchByteToken`, `matchTokenPair`, `callToken`), high-ASCII trivia fallback, inline-to-heap growth, and allocation-refusal safety.
	static immutable string pegSrc =
		"prog <- ws (decl ws)* !.\n" ~
		"@inline\n" ~
		"decl <- (kw / block) term\n" ~
		"kw <- ('export' / 'let') ![a-zA-Z0-9_] ws ident\n" ~
		"@braces\n" ~
		"block <- open_b ws (ident ws)* close_b\n" ~
		"@token\n" ~
		"open_b <- '{'\n" ~
		"@token\n" ~
		"close_b <- '}'\n" ~
		"@token\n" ~
		"term <- ';' / '\\n'\n" ~
		"@token\n" ~
		"ident <- '%' '\"' [^\"\\n]* '\"' / !keywords [a-zA-Z_\\u00C0-\\uFFFF][a-zA-Z0-9_\\u00C0-\\uFFFF]*\n" ~
		"@inline\n" ~
		"keywords <- ('export' / 'let' / 'fn') ![a-zA-Z0-9_\\u00C0-\\uFFFF]\n" ~
		"@skipped\n" ~
		"ws <- ([ \\t\\r] / tilde_comment)*\n" ~
		"@skipped\n" ~
		"tilde_comment <- '~' [^\\n]* '\\n'\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "fused-opcode grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "fused-opcode grammar compiles");

	bool sawPair = false;
	bool sawKwSet = false;
	bool sawByteTok = false;
	bool sawTokenPair = false;
	bool sawCallTok = false;
	foreach (i; 0 .. fp.dynarray.size(compiled.code)) {
		const opcode = compiled.code[i].opcode;
		if (opcode == parse.grammar.OpCode.matchCharClassPair) sawPair = true;
		if (opcode == parse.grammar.OpCode.notKeywordSet) sawKwSet = true;
		if (opcode == parse.grammar.OpCode.matchByteToken) sawByteTok = true;
		if (opcode == parse.grammar.OpCode.matchTokenPair) sawTokenPair = true;
		if (opcode == parse.grammar.OpCode.callToken && compiled.code[i].flags == ';') sawCallTok = true;
	}
	assert(sawPair, "emitted OpCode.matchCharClassPair");
	assert(sawKwSet, "emitted OpCode.notKeywordSet");
	assert(sawByteTok, "emitted OpCode.matchByteToken");
	assert(sawTokenPair, "emitted OpCode.matchTokenPair");
	assert(sawCallTok, "emitted OpCode.callToken with fastFirstByte");
	assert(fp.dynarray.size(compiled.fastTrivia) > 0, "compiled fastTrivia entry present");
	assert(compiled.fastTrivia[0].hasHighAscii, "tilde comment sets FastTriviaSpec.hasHighAscii");

	// Keyword prefix (`letter`, `export_v`, `fn1`, `fn_世界`), quoted bailout (`%"q"`), and newline/semicolon `callToken` fast/slow paths.
	static immutable string sample =
		"~ high-ascii trivia comment\n" ~
		"export letter; let export_v\n{ fn1 fn_世界 café %\"q\" x };";
	auto parsed = parseDocument(compiled, sample);
	scope(exit) free(parsed);
	assert(parsed.ok, "fused opcodes parse ASCII, keyword prefixes, UTF-8, quoted bailout, and high-ASCII trivia");
	assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "CST invariants hold");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "CST prints losslessly");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "lossless round-trip matches sample verbatim");

	immutable openRule = parse.grammar.findCompiledRule(compiled, "open_b");
	immutable closeRule = parse.grammar.findCompiledRule(compiled, "close_b");
	immutable identRule = parse.grammar.findCompiledRule(compiled, "ident");
	size_t openCount = 0;
	size_t closeCount = 0;
	size_t identCount = 0;
	foreach (token; parse.cst.documentTokensOf(parsed.tree.store, parsed.tree.root)) {
		if (token.ruleId == openRule) ++openCount;
		if (token.ruleId == closeRule) ++closeCount;
		if (token.ruleId == identRule) ++identCount;
	}
	assert(openCount == 1, "matchByteToken emits exact open_b leafToken");
	assert(closeCount == 1, "matchByteToken emits exact close_b leafToken");
	assert(identCount == 7, "matchTokenPair and bailout emit all 7 ident leafTokens");

	// Bare keyword in ident position must be rejected by `matchTokenPair` (at boundary and at EOF).
	auto badKw = parseDocument(compiled, "{ let };");
	scope(exit) free(badKw);
	assert(!badKw.ok, "bare keyword rejected by matchTokenPair");
	auto badEof = parseDocument(compiled, "export let");
	scope(exit) free(badEof);
	assert(!badEof.ok, "keyword at EOF rejected by matchTokenPair");

	// Force inline-to-heap growth for events (> 128) and CST scratch nodes (> 64), and verify allocation refusal safety.
	fp.string.String big;
	scope(exit) fp.string.free(big);
	foreach (_; 0 .. 80)
		assert(fp.string.append(big, "{ a b c };"), "build large test input");
	auto bigParsed = parseDocument(compiled, fp.string.slice(big));
	scope(exit) free(bigParsed);
	assert(bigParsed.ok, "large input growing FastStack and MaterializeScratch to heap succeeds");
	assert(parse.cst.nodeCount(bigParsed.tree.store, bigParsed.tree.root) > 80, "more than 64 CST entities materialized");
	assert(parse.cst.validateInvariants(bigParsed.tree.store, bigParsed.tree.root), "large CST satisfies invariants");

	// Verify allocation refusal leaves zero leaks during inline->heap transitions.
	foreach (limit; 0 .. 40) {
		immutable previous = fp.testing.limitAllocations(limit);
		auto limited = parseDocument(compiled, fp.string.slice(big));
		fp.testing.restoreAllocator(previous);
		free(limited);
	}
}

@system unittest {
	// Partial predictive dispatch, peekByte, jumpIfNotByte, guardTriviaByte, matchTriviaByteOrJump, matchByteTrivia, matchTokenPairTrivia, and callTokenTrivia.
	static immutable string pegSrc =
		"prog <- ws (item ws)* !.\n" ~
		"item <- ident (ws '=' ^item_err ws val)? (ws '&' &'(' '(' ident ')')? ws (':' ws ident)? term ws\n" ~
		"@inline\n" ~
		"val <- '{' ws ident ws '}' / raw_str / str_lit / ident / mod_call\n" ~
		"@token\n" ~
		"raw_str <- '###' [^#]* '###'\n" ~
		"@token\n" ~
		"str_lit <- '#' [^#]* '#'\n" ~
		"mod_call <- 'tail' ![a-zA-Z0-9_] ws ident\n" ~
		"@token\n" ~
		"term <- ';' / '\\n'\n" ~
		"@token\n" ~
		"ident <- !('tail' ![a-zA-Z0-9_]) [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@skipped\n" ~
		"ws <- ([ \\t\\n\\r\\u00A0] / line_comment)*\n" ~
		"@skipped\n" ~
		"line_comment <- '//' [^\\n]*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "partial-predict grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "partial-predict grammar compiles");

	bool sawPredict = false;
	bool sawPeek = false;
	bool sawJumpByte = false;
	bool sawGuardTrivia = false;
	bool sawMatchTriviaByte = false;
	bool sawByteTrivia = false;
	bool sawTokenPairTrivia = false;
	bool sawCallTokenTrivia = false;
	foreach (i; 0 .. fp.dynarray.size(compiled.code)) {
		const opcode = compiled.code[i].opcode;
		if (opcode == parse.grammar.OpCode.predict) sawPredict = true;
		if (opcode == parse.grammar.OpCode.peekByte) sawPeek = true;
		if (opcode == parse.grammar.OpCode.jumpIfNotByte) sawJumpByte = true;
		if (opcode == parse.grammar.OpCode.guardTriviaByte) sawGuardTrivia = true;
		if (opcode == parse.grammar.OpCode.matchTriviaByteOrJump) sawMatchTriviaByte = true;
		if (opcode == parse.grammar.OpCode.matchByteTrivia) sawByteTrivia = true;
		if (opcode == parse.grammar.OpCode.matchTokenPairTrivia) sawTokenPairTrivia = true;
		if (opcode == parse.grammar.OpCode.callTokenTrivia) sawCallTokenTrivia = true;
	}
	assert(sawPredict, "overlapping choice emits partial OpCode.predict");
	assert(sawPeek, "positive 1-byte lookahead emits OpCode.peekByte");
	assert(sawJumpByte, "singleton FIRST guard emits OpCode.jumpIfNotByte");
	assert(sawGuardTrivia, "trivia-prefixed optional without cut emits OpCode.guardTriviaByte");
	assert(sawMatchTriviaByte, "trivia-prefixed committed optional emits OpCode.matchTriviaByteOrJump");
	assert(sawByteTrivia, "literal byte followed by trivia emits OpCode.matchByteTrivia");
	assert(sawTokenPairTrivia, "tokenPair followed by trivia emits OpCode.matchTokenPairTrivia");
	assert(sawCallTokenTrivia, "callToken followed by trivia emits OpCode.callTokenTrivia");

	static immutable string sample =
		"a = { x };\n" ~
		"b = ###raw###;\n" ~
		"c = #str#;\n" ~
		"d = tail_var : tag;\n" ~
		"e = tail fn_name &(arg);\n" ~
		"f // comment before equals\n = y;\n" ~
		"g\u00A0= z;\n" ~
		"h;\n";
	auto parsed = parseDocument(compiled, sample);
	scope(exit) free(parsed);
	assert(parsed.ok, "partial-predict, peekByte, jumpIfNotByte, and guardTriviaByte parse all cases");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "partial-predict CST prints losslessly");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "partial-predict lossless output matches verbatim");
}

@system unittest { // defaultMaxSteps scales proportionally for large sources while honoring explicit caller limits
	static import parse.peg;
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, "start <- 'a'+");
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "scaling test grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "scaling test grammar compiles");

	fp.string.String largeSource;
	scope(exit) fp.string.free(largeSource);
	foreach (_; 0 .. 5000) assert(fp.string.append(largeSource, "a"), "appends test bytes");

	VmInlineBuffers buffers;
	VmState state;
	scope(exit) freeVmState(state);
	initVmState(state, buffers, &compiled, fp.string.slice(largeSource), ParseOptions.init, false);
	assert(state.options.maxSteps == 5000 * 2048, "default maxSteps scales with large source length");

	ParseOptions capped;
	capped.maxSteps = 1234;
	VmState cappedState;
	scope(exit) freeVmState(cappedState);
	initVmState(cappedState, buffers, &compiled, fp.string.slice(largeSource), capped, false);
	assert(cappedState.options.maxSteps == 1234, "explicit maxSteps override is preserved");

	VmState probeState;
	scope(exit) freeVmState(probeState);
	initVmState(probeState, buffers, &compiled, fp.string.slice(largeSource), ParseOptions.init, true);
	assert(probeState.options.maxSteps == defaultMaxSteps, "probe runs keep defaultMaxSteps without scaling");
}

@system unittest {
	// Scoped captures and backreferences handle DOIR raw strings, Rust/Lua long delimiters, XML/HTML tags, heredocs, nested captures, and cross-rule `<push>` + `<scope>`.
	static import parse.peg;
	static immutable string pegSrc =
		"doc <- (ws item)* ws !.\n" ~
		"item <- RawString / RustRaw / LuaLong / HtmlTag / Heredoc / NestedCap / CrossRule / StringLit / Ident\n" ~
		"@token\n" ~
		"RawString <- $q=('\"\"\"' '\"'*) (!($q !'\"') ('\"'+ / .))* $q !'\"'\n" ~
		"@token\n" ~
		"RustRaw <- 'r' $h='#'* '\"' (!('\"' $h) .)* '\"' $h\n" ~
		"@token\n" ~
		"LuaLong <- '[' $e='='* '[' (!(']' $e ']') .)* ']' $e ']'\n" ~
		"HtmlTag <- '<' $tag=[a-zA-Z]+ '>' (!('</' i$tag '>') .)* '</' i$tag '>'\n" ~
		"Heredoc <- '<<' $end=[A-Z]+ '\\n' <until(<sol> $end ('\\n' / !.))> <sol> $end '\\n'?\n" ~
		"NestedCap <- '(' $outer=($inner=[a-z]+ '-' $inner) '=' $outer ')'\n" ~
		"CrossRule <- <scope(OpenMark ':' CloseMark)>\n" ~
		"OpenMark <- <push($mark, [a-z]+)>\n" ~
		"CloseMark <- $mark\n" ~
		"@token\n" ~
		"StringLit <- '\"' [^\"\\n]* '\"'\n" ~
		"@token\n" ~
		"Ident <- [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@skipped\n" ~
		"ws <- [ \\t\\r\\n]*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "context-sensitive backreference grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "context-sensitive backreference grammar compiles");
	assert(compiled.usesContextState, "compiled grammar marks usesContextState");

	immutable rawRule = parse.grammar.findRule(grammar, "RawString");
	assert(parse.grammar.byteSetContains(compiled.rules[rawRule].firstSet, '"'), "RawString FIRST set contains '\"'");
	assert(!parse.grammar.byteSetContains(compiled.rules[rawRule].firstSet, 'r'), "RawString FIRST set excludes unrelated bytes");

	bool sawScanUntil = false;
	bool sawPredict = false;
	foreach (index; 0 .. fp.dynarray.size(compiled.code)) {
		if (compiled.code[index].opcode == parse.grammar.OpCode.scanUntilBackref) sawScanUntil = true;
		if (compiled.code[index].opcode == parse.grammar.OpCode.predict) sawPredict = true;
	}
	assert(sawScanUntil, "RawString/RustRaw/LuaLong loops emit OpCode.scanUntilBackref");
	assert(sawPredict, "item choice retains OpCode.predict with backreference rules");

	static immutable string sample =
		"\"\"\"hello\"\"\" " ~
		"\"\"\"\"has \"\"\" inside\"\"\"\" " ~
		"\"\"\"has \"\"\"\" inside\"\"\" " ~
		"\"\"\"\"\"\" " ~
		"r###\"raw \"##\" text\"### " ~
		"[===[lua [==] body]===] " ~
		"<DIV>case-folded</div> " ~
		"(ab-ab=ab-ab) " ~
		"sig:sig\n" ~
		"<<EOF\nline one\n  EOF not at sol\nEOF\n";

	auto parsed = parseDocument(compiled, sample);
	scope(exit) free(parsed);
	assert(parsed.ok, "all backreference forms parse cleanly");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "backreference CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "backreference CST round-trips verbatim");

	// Mismatched tags, wrong quote run length, and leaked cross-rule captures must fail.
	static immutable string[4] badInputs = [
		"\"\"\"unclosed\"\"\"\"",
		"<DIV>mismatch</span>",
		"(ab-ab=cd-cd)",
		"sig:other",
	];
	foreach (bad; badInputs) {
		auto failed = parseDocument(compiled, bad);
		scope(exit) free(failed);
		assert(!failed.ok, "mismatched backreference input is rejected");
	}
}

@system unittest {
	// Indentation (`@indent`, `<same>`, multi-level dedent), alignment (`@align`, `<more>`, `<ge>`, `<dedent>`, `<sol>`), scoped mode flags (`@with`, `<if>`, `<unless>`), and `@indent_policy`.
	static import parse.peg;
	static immutable string pyPeg =
		"@indent_policy(tabs: tabstop, width: 4)\n" ~
		"prog <- blank* (hws <same> stmt blank*)* !.\n" ~
		"stmt <- def_stmt / expr_stmt\n" ~
		"def_stmt <- 'def' hws ident '():' line_end blank* hws block\n" ~
		"@indent\n" ~
		"block <- stmt (blank* hws <same> stmt)*\n" ~
		"expr_stmt <- expr line_end?\n" ~
		"expr <- paren_expr / ident\n" ~
		"@with(free_layout)\n" ~
		"paren_expr <- '(' layout_ws expr (layout_ws '+' layout_ws expr)* layout_ws ')'\n" ~
		"layout_ws <- (<if(free_layout)> [ \\t\\r\\n] / <unless(free_layout)> [ \\t])*\n" ~
		"blank <- [ \\t]* ('#' [^\\n]*)? '\\n'\n" ~
		"line_end <- [ \\t]* ('#' [^\\n]*)? ('\\n' / !.)\n" ~
		"@token\nident <- [a-z_][a-z0-9_]*\n" ~
		"@skipped\nhws <- [ \\t]*\n";

	parse.grammar.Grammar pyGrammar;
	scope(exit) parse.grammar.free(pyGrammar);
	auto pyLoaded = parse.peg.parsePegInto(pyGrammar, pyPeg);
	scope(exit) parse.peg.free(pyLoaded);
	assert(pyLoaded.ok, "Python-style layout grammar loads");
	auto pyCompiled = parse.grammar.compileGrammar(pyGrammar);
	scope(exit) parse.grammar.free(pyCompiled);
	assert(pyCompiled.ok, "Python-style layout grammar compiles");
	assert(pyCompiled.usesContextState, "compiled grammar marks usesContextState");
	assert(pyCompiled.indentPolicy.tabs == parse.grammar.TabPolicy.tabstop, "indent policy records tabs: tabstop");
	assert(pyCompiled.indentPolicy.tabWidth == 4, "indent policy records width: 4");

	static immutable string pySample =
		"# top comment\n" ~
		"def outer():\n" ~
		"    def inner():\n" ~
		"        alpha\n" ~
		"\t\tbeta\n" ~
		"    (\n" ~
		"x +\n" ~
		"      y\n" ~
		"    )\n" ~
		"done\n";
	auto pyParsed = parseDocument(pyCompiled, pySample);
	scope(exit) free(pyParsed);
	assert(pyParsed.ok, "nested indent, multi-level dedent, tab=4 spaces, comments, and free_layout parens parse cleanly");

	// Reject policy rejects literal tabs inside leading indentation.
	static immutable string rejectTabPeg =
		"@indent_policy(tabs: reject, width: 4)\n" ~
		"prog <- (hws <same> item)* !.\n" ~
		"item <- 'a' '\\n' hws block\n" ~
		"@indent\n" ~
		"block <- [a-z] '\\n' (hws <same> [a-z] '\\n')*\n" ~
		"@skipped\nhws <- [ \\t]*\n";
	parse.grammar.Grammar rejectGrammar;
	scope(exit) parse.grammar.free(rejectGrammar);
	auto rejLoaded = parse.peg.parsePegInto(rejectGrammar, rejectTabPeg);
	scope(exit) parse.peg.free(rejLoaded);
	assert(rejLoaded.ok, "reject-tab grammar loads");
	auto rejCompiled = parse.grammar.compileGrammar(rejectGrammar);
	scope(exit) parse.grammar.free(rejCompiled);
	assert(rejCompiled.ok, "reject-tab grammar compiles");
	auto badTab = parseDocument(rejCompiled, "a\n\tb\n");
	scope(exit) free(badTab);
	assert(!badTab.ok, "reject tab policy fails on literal tab indentation");
	auto goodSpaces = parseDocument(rejCompiled, "a\n  b\n");
	scope(exit) free(goodSpaces);
	assert(goodSpaces.ok, "reject tab policy accepts spaces indentation");

	// Haskell/YAML column alignment (`@align`, `<same>`, `<more>`, `<ge>`, `<dedent>`, `<sol>`).
	static immutable string alignPeg =
		"doc <- 'let' ' ' bindings 'in' ' ' ident '\\n'? !.\n" ~
		"@align\n" ~
		"bindings <- binding (hws <same> binding)*\n" ~
		"binding <- ident ' ' '=' ' ' value '\\n' (hws <more> value '\\n')*\n" ~
		"value <- <ge> ident\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@skipped\nhws <- [ \\t]*\n";
	parse.grammar.Grammar alignGrammar;
	scope(exit) parse.grammar.free(alignGrammar);
	auto alignLoaded = parse.peg.parsePegInto(alignGrammar, alignPeg);
	scope(exit) parse.peg.free(alignLoaded);
	assert(alignLoaded.ok, "alignment grammar loads");
	auto alignCompiled = parse.grammar.compileGrammar(alignGrammar);
	scope(exit) parse.grammar.free(alignCompiled);
	assert(alignCompiled.ok, "alignment grammar compiles");

	static immutable string alignSample =
		"let alpha = one\n" ~
		"      two\n" ~
		"    beta = three\n" ~
		"in done\n";
	auto alignParsed = parseDocument(alignCompiled, alignSample);
	scope(exit) free(alignParsed);
	assert(alignParsed.ok, "@align with <same>, <more>, <ge>, and implicit dedent parses cleanly");
}

@system unittest {
	// Backtrack-safe context-aware hooks (`@hook(name)` + `registerContextHook`) read/push context and roll back cleanly on failed branches.
	static import parse.peg;
	struct HookSlots {
		parse.grammar.CaptureSlotId keySlot;
		parse.grammar.FlagId activeFlag;
	}

	static parse.grammar.LexicalMatch pushKeyHook(const(char)[] source, size_t offset, void* userData, ref parse.grammar.ContextHookView context) @nogc nothrow {
		const slots = cast(const(HookSlots)*) userData;
		if (!context.isFlagSet(context.vmState, slots.activeFlag)) return parse.grammar.LexicalMatch.init;
		size_t cursor = offset;
		while (cursor < source.length && source[cursor] >= 'a' && source[cursor] <= 'z') ++cursor;
		if (cursor == offset) return parse.grammar.LexicalMatch.init;
		if (!context.pushCapture(context.vmState, slots.keySlot, offset, cursor)) return parse.grammar.LexicalMatch.init;
		return parse.grammar.LexicalMatch(cursor, parse.grammar.invalidToken, true);
	}

	static parse.grammar.LexicalMatch checkKeyHook(const(char)[] source, size_t offset, void* userData, ref parse.grammar.ContextHookView context) @nogc nothrow {
		const slots = cast(const(HookSlots)*) userData;
		const captured = context.peekCapture(context.vmState, slots.keySlot);
		if (captured.length == 0 || offset + captured.length > source.length) return parse.grammar.LexicalMatch.init;
		if (source[offset .. offset + captured.length] != captured) return parse.grammar.LexicalMatch.init;
		return parse.grammar.LexicalMatch(offset + captured.length, parse.grammar.invalidToken, true);
	}

	static immutable string pegSrc =
		"@with(enabled)\n" ~
		"doc <- (bad_branch / good_branch) !.\n" ~
		"bad_branch <- key ':' '!' check_key\n" ~
		"good_branch <- key ':' check_key\n" ~
		"@hook(push_key)\n" ~
		"key <- [a-z]+\n" ~
		"@hook(check_key)\n" ~
		"check_key <- [a-z]+\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "context-hook grammar loads");

	HookSlots slots;
	slots.keySlot = parse.grammar.internCaptureSlot(grammar, "hook_key");
	slots.activeFlag = parse.grammar.internFlag(grammar, "enabled");
	assert(parse.grammar.registerContextHook(grammar, "push_key", &pushKeyHook, &slots) != parse.grammar.noHook, "push_key registers");
	assert(parse.grammar.registerContextHook(grammar, "check_key", &checkKeyHook, &slots) != parse.grammar.noHook, "check_key registers");

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "context-hook grammar compiles");

	auto parsed = parseDocument(compiled, "hello:hello");
	scope(exit) free(parsed);
	assert(parsed.ok, "speculative failed branch rolls back hook capture and second branch succeeds");
	auto mismatch = parseDocument(compiled, "hello:world");
	scope(exit) free(mismatch);
	assert(!mismatch.ok, "mismatched check_key hook rejects input");
}

@system unittest {
	// Incremental reparsing reuses untouched `@top` indented siblings, falls back on dedent edits, and guards `"""..."""` raw strings in delimited blocks.
	static import parse.peg;
	static immutable string pyPeg =
		"prog <- func+ !.\n" ~
		"@top\n" ~
		"func <- hws <same> 'def' ' ' ident ':\\n' hws body\n" ~
		"@indent\n" ~
		"body <- ident '\\n' (hws <same> ident '\\n')*\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@skipped\nhws <- [ \\t]*\n";
	parse.grammar.Grammar pyGrammar;
	scope(exit) parse.grammar.free(pyGrammar);
	auto pyLoaded = parse.peg.parsePegInto(pyGrammar, pyPeg);
	scope(exit) parse.peg.free(pyLoaded);
	assert(pyLoaded.ok, "incremental indent grammar loads");
	auto pyCompiled = parse.grammar.compileGrammar(pyGrammar);
	scope(exit) parse.grammar.free(pyCompiled);
	assert(pyCompiled.ok, "incremental indent grammar compiles");

	static immutable string pyInitial = "def first:\n  one\n  two\ndef second:\n  three\n";
	auto pyParsed = parseDocument(pyCompiled, pyInitial);
	scope(exit) free(pyParsed);
	assert(pyParsed.ok, "initial indented doc parses");
	immutable secondFuncBefore = parse.cst.childrenOf(pyParsed.tree.store, pyParsed.tree.root)[1];

	// Balanced edit inside `first`'s indented body reuses `second` without full reparse.
	immutable balancedPos = fp.string.find(pyInitial, "one", 0);
	immutable balancedInc = parseIncremental(pyCompiled, pyParsed.tree.store, pyParsed.tree.root, parse.cst.SourceEdit(balancedPos, balancedPos + 3, "updated"));
	assert(balancedInc.ok, "balanced indent edit reparses cleanly");
	assert(!balancedInc.stats.fellBackToFull, "balanced indent edit stays incremental");
	assert(parse.cst.childrenOf(pyParsed.tree.store, pyParsed.tree.root)[1] == secondFuncBefore, "untouched second function retains exact EntityId");

	// Dedenting a line inside `first`'s body violates indent balance and falls back cleanly.
	const afterBalanced = parse.cst.sourceOf(pyParsed.tree.store, pyParsed.tree.root);
	immutable twoIndentPos = fp.string.find(afterBalanced, "  two", 0);
	immutable dedentInc = parseIncremental(pyCompiled, pyParsed.tree.store, pyParsed.tree.root, parse.cst.SourceEdit(twoIndentPos, twoIndentPos + 2, ""));
	assert(dedentInc.stats.fellBackToFull, "dedent edit inside indented anchor triggers safe full-reparse fallback");

	// Raw string `"""..."""` delimiter guard inside `{ ... }` blocks triggers safe fallback when quote runs change.
	static immutable string bracePeg =
		"prog <- (ws block)+ ws !.\n" ~
		"@braces\n" ~
		"block <- '{' ws RawString ws '}'\n" ~
		"@token\n" ~
		"RawString <- $q=('\"\"\"' '\"'*) (!($q !'\"') ('\"'+ / .))* $q !'\"'\n" ~
		"@skipped\n" ~
		"ws <- [ \\t\\r\\n]*\n";
	parse.grammar.Grammar braceGrammar;
	scope(exit) parse.grammar.free(braceGrammar);
	auto braceLoaded = parse.peg.parsePegInto(braceGrammar, bracePeg);
	scope(exit) parse.peg.free(braceLoaded);
	assert(braceLoaded.ok, "raw-string brace grammar loads");
	auto braceCompiled = parse.grammar.compileGrammar(braceGrammar);
	scope(exit) parse.grammar.free(braceCompiled);
	assert(braceCompiled.ok, "raw-string brace grammar compiles");

	static immutable string braceInitial = "{ \"\"\"alpha\"\"\" } { \"\"\"beta\"\"\" }";
	auto braceParsed = parseDocument(braceCompiled, braceInitial);
	scope(exit) free(braceParsed);
	assert(braceParsed.ok, "brace raw-string doc parses");

	// Turning the closing `"""` into `""""` unbalances the raw string and forces full fallback.
	immutable closeQuotePos = fp.string.find(braceInitial, "alpha\"\"\"", 0) + 5;
	immutable quoteInc = parseIncremental(braceCompiled, braceParsed.tree.store, braceParsed.tree.root, parse.cst.SourceEdit(closeQuotePos, closeQuotePos, "\""));
	assert(quoteInc.stats.fellBackToFull, "unbalancing a raw string inside a delimited block falls back safely");
}

@system unittest {
	// Allocation refusal during context-sensitive parsing (captures, indentation, and fields) cleans up without leaking.
	static import parse.peg;
	static immutable string pegSrc =
		"prog <- item+ !.\n" ~
		"item <- name:$q=[a-z]+ '=' body:$q '\\n' hws block\n" ~
		"@indent\n" ~
		"block <- [a-z]+ '\\n' (hws <same> [a-z]+ '\\n')*\n" ~
		"@skipped\nhws <- [ \\t]*\n";
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSrc);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "OOM context grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "OOM context grammar compiles");

	static immutable string sample = "aa=aa\n  one\n  two\nbb=bb\n  three\n";
	for (size_t budget = 0; budget < 64; ++budget) {
		immutable previous = fp.testing.limitAllocations(budget);
		auto parsed = parseDocument(compiled, sample);
		fp.testing.restoreAllocator(previous);
		immutable ok = parsed.ok;
		free(parsed);
		if (ok) break;
	}
}

@system unittest {
	// An explicit token directly after an unnamed literal stays its own leaf, both for a single literal and for a longer expression.
	static immutable uint[2][1] letters = [['a', 'z']];
	static immutable string text = "(let)";
	foreach (singleLiteral; 0 .. 2) {
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		immutable rule = parse.grammar.addRule(grammar, "program");
		immutable inner = singleLiteral == 1 ? parse.grammar.exprLiteral(grammar, "let") : parse.grammar.exprOneOrMore(grammar, parse.grammar.exprCharClass(grammar, letters[]));
		immutable parse.grammar.ExprId[3] items = [parse.grammar.exprLiteral(grammar, "("), parse.grammar.exprToken(grammar, inner, 7), parse.grammar.exprLiteral(grammar, ")")];
		parse.grammar.setRuleBody(grammar, rule, parse.grammar.exprSequence(grammar, items[]));
		parse.grammar.setStartRule(grammar, rule);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);
		assert(compiled.ok, "explicit token grammar compiles");
		auto parsed = parseDocument(compiled, text);
		scope(exit) free(parsed);
		assert(parsed.ok, "explicit token sample parses");
		assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "leaves cover the source without overlapping");
		const leaves = parse.cst.documentTokensOf(parsed.tree.store, parsed.tree.root);
		assert(leaves.length == 3, "the token does not merge with its neighbours");
		assert(leaves[0].byteLength == 1, "the preceding literal keeps its own span");
		assert(leaves[1].tokenKind == 7, "the middle leaf carries the token kind");
		assert(leaves[1].byteLength == 3, "the token covers the word");
	}
}

@system unittest {
	// A misspelled backtick keyword is still repaired like a plain literal.
	static import parse.peg;
	static immutable string pegSource = "@default_skip(ws)\nprogram <- statement+ !.\n@top\nstatement <- `begin` name ^ `end` ';'\n@token\nname <- !<reserved> [a-z]+\n@skipped\nws <- [ ]*\n";
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSource);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "keyword grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "keyword grammar compiles");

	auto good = parseDocument(compiled, "begin alpha end;");
	scope(exit) free(good);
	assert(good.ok, "correct keywords parse");
	size_t keywordCount = 0;
	foreach (leaf; parse.cst.documentTokensOf(good.tree.store, good.tree.root))
		if (leaf.tokenKind == parse.grammar.keywordToken) ++keywordCount;
	assert(keywordCount == 2, "both keywords have their own leaf");

	auto misspelled = parseDocument(compiled, "begin alpha ebd;");
	scope(exit) free(misspelled);
	assert(!misspelled.ok, "misspelled keyword is an error");
	assert(misspelled.errorCount == 1, "misspelled keyword is repaired with one diagnostic");
	assert(parse.cst.validateInvariants(misspelled.tree.store, misspelled.tree.root), "repaired tree satisfies all invariants");
}
