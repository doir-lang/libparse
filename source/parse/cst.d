/// ECRS-backed lossless Concrete Syntax Tree (`SyntaxNode`, `Children`, `Parent`, `DocumentTokens`, `DocumentSource`, `DiagnosticInfo`, and `DocumentDiagnostics`) plus balanced-delimiter and top-level incremental reparsing primitives.
/// Every CST structural node, flat leaf-token stream, diagnostic, and quick-fix lives as entities and components inside an `ecrs.context.Context`, directly compatible with `ecrs.tree.View`, `fp.tree` algorithms, and `ecrs.datalog`.
module parse.cst;

static import ecrs.context;
static import ecrs.registry;
static import ecrs.relation;
static import ecrs.tree;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.tree;
static import parse.grammar;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum CST nesting depth supported by tree views and iterative walkers.
enum size_t maxCstDepth = 2048;

/// Maximum number of CST entities permitted in a single document.
enum size_t maxCstNodes = 4_000_000;

/// Controls whether plain leaf tokens, trivia, and raw punctuation live only in `DocumentTokens` or also as individual ECRS entities.
enum CstStorageMode : ubyte {
	compact, /// Structural rules and action-bearing tokens become ECRS entities; all leaves live in the root's flat `DocumentTokens` component.
	expanded, /// Materialize every leaf token, trivia, error, and missing event as an individual ECRS entity in addition to `DocumentTokens`.
}

/// Bitflags attached to `SyntaxNode.flags` and `TokenEntry.flags`.
enum NodeFlag : ubyte {
	none = 0, /// Clean node with no errors or special tags.
	hasError = 1 << 0, /// Node or one of its descendants is an `error` or `missing` leaf.
	hasTrivia = 1 << 1, /// Node or one of its descendants contains trivia.
	delimited = 1 << 2, /// Node represents a balanced delimiter container.
	recovered = 1 << 3, /// Node was produced through error recovery or an error production.
	hasChildren = 1 << 4, /// Node owns at least one child CST entity in `Children`.
}

/// Kind of a CST node entity or `TokenEntry`.
enum NodeKind : ubyte {
	rule, /// Non-terminal syntax rule node.
	token, /// Lexical leaf token.
	trivia, /// Whitespace or comment leaf preserved verbatim.
	error, /// Unexpected source bytes wrapped during error recovery.
	missing, /// Zero-width synthetic leaf marking an omitted expected token.
}

/// Diagnostic severity stored on ECRS diagnostic entities.
enum DiagnosticSeverity : ubyte {
	info, /// Informational note.
	warning, /// Non-fatal warning.
	error, /// Syntax or recovery error.
}

/// Half-open UTF-8 byte span `[startByte, endByte)`.
struct ByteSpan {
	size_t startByte = 0; /// Inclusive start byte offset.
	size_t endByte = 0; /// Exclusive end byte offset.
}

/// One 16-byte leaf token, trivia, error, or missing record stored contiguously inside `DocumentTokens`.
struct TokenEntry {
	uint startByte = 0; /// Absolute UTF-8 start byte offset in `DocumentSource`.
	uint byteLength = 0; /// Exact UTF-8 byte width of this leaf (`0` for `missing`).
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Rule that produced this leaf, or `invalidRule` for unnamed literals/errors.
	parse.grammar.TokenKind tokenKind = parse.grammar.invalidToken; /// Explicit leaf token kind, or `invalidToken`.
	NodeKind kind = NodeKind.token; /// Leaf category (`token`, `trivia`, `error`, or `missing`).
	ubyte flags = NodeFlag.none; /// Combination of `NodeFlag` bits.
}

/// Flat contiguous leaf-token and trivia stream stored as an ECRS component on a document root entity.
/// Every byte of `DocumentSource` is covered contiguously by `tokens` in document order.
struct DocumentTokens {
	fp.dynarray.DynamicArray!TokenEntry tokens; /// Ordered leaf tokens, trivia, error, and missing entries.
}

/// CST node payload component stored on every CST entity in the ECRS `Context`.
struct SyntaxNode {
	size_t startByte = 0; /// Absolute UTF-8 start byte offset in `DocumentSource` (`endByte = startByte + byteLength`).
	uint byteLength = 0; /// Exact UTF-8 byte width covered by this subtree (`0` for `missing` or empty rules).
	uint firstToken = 0; /// First index in the root's `DocumentTokens` covered by this subtree.
	uint tokenCount = 0; /// Number of contiguous entries in `DocumentTokens` covered by this subtree.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Rule that produced this node, or `invalidRule`.
	parse.grammar.TokenKind tokenKind = parse.grammar.invalidToken; /// Explicit leaf token kind, or `invalidToken`.
	NodeKind kind = NodeKind.rule; /// Node category.
	ubyte flags = NodeFlag.none; /// Combination of `NodeFlag` bits.
	parse.grammar.FieldId fieldId = parse.grammar.invalidField; /// Named child field id (`field:expr`), or `invalidField`.
}

/// Ordered child CST node entities of an internal CST node (`ecrs.relation.Relates`).
struct Children {
	mixin ecrs.relation.Relates;
}

/// Enclosing parent CST node entity of a non-root CST node (`ecrs.relation.Relates!"parent"`).
struct Parent {
	mixin ecrs.relation.Relates!"parent";
}

/// Owned verbatim UTF-8 source text stored on a document root entity in the ECRS `Context`.
struct DocumentSource {
	fp.string.String text; /// Owned UTF-8 source buffer.
	size_t cachedNodeCount = 0; /// Cached CST entity count under this root (`0` when uncached).
}

/// Ordered diagnostic entities attached to a document root entity (`ecrs.relation.Relates`).
struct DocumentDiagnostics {
	mixin ecrs.relation.Relates;
}

/// Single byte-range source edit used by quick-fixes and incremental reparsing.
struct TextEdit {
	size_t startByte = 0; /// Inclusive start byte offset.
	size_t endByte = 0; /// Exclusive end byte offset.
	fp.string.String replacement; /// Owned UTF-8 replacement text (empty deletes the range).
}

/// Structured quick-fix offered for a syntax diagnostic.
struct QuickFix {
	fp.string.String title; /// Owned menu title shown to the user.
	fp.dynarray.DynamicArray!TextEdit edits; /// Ordered non-overlapping edits composing this fix.
	bool preferred = false; /// Whether editors may apply this fix automatically.
}

/// Diagnostic payload component stored on diagnostic entities inside the ECRS `Context`.
struct DiagnosticInfo {
	size_t startByte = 0; /// Inclusive primary byte offset.
	size_t endByte = 0; /// Exclusive primary byte offset.
	fp.string.String code; /// Short diagnostic code (such as `"P001"`).
	fp.string.String message; /// Human-readable diagnostic headline.
	fp.string.String expected; /// Expected token or rule description, if known.
	fp.dynarray.DynamicArray!QuickFix fixes; /// Attached quick-fixes in preference order.
	parse.grammar.LabelId failureLabel = parse.grammar.invalidLabel; /// Labeled failure id, if any.
	DiagnosticSeverity severity = DiagnosticSeverity.error; /// Diagnostic severity.
}

/// Link from a diagnostic entity to the CST node entity it was emitted against.
struct DiagnosticTarget {
	mixin ecrs.relation.Relates!"node";
}

/// Read-only `ecrs.tree.View` over CST node entities, usable with all `fp.tree` algorithms.
alias CstView = ecrs.tree.View!(Children, maxCstDepth, Parent);

/// Flat parse event kind recorded by `parse.vm` before ECRS materialization.
enum EventKind : ubyte {
	openNode, /// Opens a rule or composite CST node.
	closeNode, /// Closes the active CST node.
	leafToken, /// Emits a token leaf covering `[startByte, endByte)`.
	leafTrivia, /// Emits a trivia leaf covering `[startByte, endByte)`.
	leafError, /// Emits an error leaf covering `[startByte, endByte)`.
	leafMissing, /// Emits a zero-width missing leaf at `startByte`.
	entityToken, /// Emits a leaf token that always materializes as an ECRS entity (for `@token` rules carrying `@action`).
	fieldMark, /// Attaches `FieldId` (stored in `tokenKind`) to the immediately preceding materialized CST entity without emitting a token.
}

/// One parse event recorded during bytecode execution and replayed into ECRS once committed.
struct ParseEvent {
	uint startByte = 0; /// Inclusive start byte offset (relative to the slice being parsed).
	uint endByte = 0; /// Exclusive end byte offset.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Associated rule id, if any.
	parse.grammar.TokenKind tokenKind = parse.grammar.invalidToken; /// Associated token kind, if any.
	EventKind kind = EventKind.leafToken; /// Event kind.
	ubyte flags = NodeFlag.none; /// Extra `NodeFlag` bits.
}

/// Incremental text replacement applied to an existing document.
struct SourceEdit {
	size_t startByte = 0; /// Inclusive byte offset where replacement begins.
	size_t oldEndByte = 0; /// Exclusive byte offset where the replaced range ended.
	const(char)[] replacement; /// Borrowed UTF-8 replacement slice.
}

/// Result of `findReparseAnchor`: the narrowest reusable subtree enclosing a `SourceEdit`.
struct ReparseAnchor {
	ecrs.registry.EntityId anchorEntity = ecrs.registry.invalidEntity; /// Existing CST entity to replace, or `root` on full reparse.
	ecrs.registry.EntityId parentEntity = ecrs.registry.invalidEntity; /// Parent of `anchorEntity`, or `invalidEntity` for root.
	size_t childIndex = 0; /// Position of `anchorEntity` in `parentEntity`'s `Children`.
	size_t startByte = 0; /// Inclusive start byte of the anchor in both old and updated text.
	size_t oldEndByte = 0; /// Exclusive end byte of the anchor in the previous text.
	size_t newEndByte = 0; /// Exclusive end byte of the anchor in the updated text.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Grammar rule that must parse `[startByte, newEndByte)`.
	bool isFullReparse = true; /// True if the entire document must be reparsed from the start rule.
}

/// Callback invoked for CST entity lifecycle notifications during incremental reparsing.
alias CstEntityHook = void function(void* userData, ecrs.registry.EntityId entity) @nogc nothrow;

/// Optional callbacks notified during `removeSubtree`, `replaceSubtreeInStore`, and `parse.vm.parseIncremental` so external layers (such as `parse.query`) can track removed, created, modified, or offset-shifted CST entities without coupling `parse.cst` to any query engine.
struct CstChangeHooks {
	CstEntityHook beforeRemove = null; /// Invoked before each removed CST entity is deleted from the store.
	CstEntityHook onChanged = null; /// Invoked for each newly created or structurally modified CST entity (including ancestors up to root).
	CstEntityHook onShifted = null; /// Optional hook invoked for untouched sibling entities whose byte or token offsets shifted.
	void* userData = null; /// Opaque caller state forwarded to each callback.
}

/// Self-contained parsed CST holding an owned `ecrs.context.Context` and its root entity.
/// Callers embedding `libparse` in a larger compiler may also materialize directly into their own `ecrs.context.Context`.
/// Release with `scope(exit) free(tree)`.
struct SyntaxTree {
	ecrs.context.Context store; /// ECRS store holding all CST node entities, `DocumentTokens`, `DocumentSource`, and diagnostics.
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity; /// Root CST entity inside `store`.
}


// --- lifecycle ---------------------------------------------------------------

/// Initializes an empty `SyntaxTree` with a freshly created ECRS `Context`.
///
/// Returns: Empty `SyntaxTree`; release with `free`.
///
/// Examples:
/// ---
/// auto tree = createSyntaxTree();
/// scope(exit) free(tree);
/// assert(tree.root == ecrs.registry.invalidEntity);
/// ---
SyntaxTree createSyntaxTree() {
	SyntaxTree tree;
	tree.store = ecrs.context.create();
	tree.root = ecrs.registry.invalidEntity;
	return tree;
}

/// Releases the ECRS `Context` and every CST entity, token buffer, source buffer, diagnostic, and quick-fix owned by `tree`.
///
/// Params:
///   tree = Syntax tree to release.
///
/// Examples:
/// ---
/// auto tree = createSyntaxTree();
/// free(tree);
/// assert(tree.root == ecrs.registry.invalidEntity);
/// ---
void free(ref SyntaxTree tree) {
	ecrs.context.free(tree.store);
	tree.root = ecrs.registry.invalidEntity;

	assert(tree.root == ecrs.registry.invalidEntity, "syntax tree root cleared after free");
}


// --- materialization and ECRS mutations --------------------------------------

/// Controls whether `populateCompactFast` may trust precomputed `NodeFlag` bits on VM-emitted `ParseEvent`s.
package(parse) enum EventFlagsMode : ubyte {
	compute,
	precomputed,
}

/// Result returned by `materializeEventsCounted` pairing the created root entity with the exact count of materialized CST entities.
package(parse) struct MaterializedRoot {
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity;
	size_t nodeCount = 0;
}

// wrapper: public API returning only the root entity from materializeEventsCounted
/// Materializes a balanced `ParseEvent` stream into ECRS entities and `DocumentTokens` inside `store` starting at `baseOffset`, returning the root `EntityId` or `invalidEntity` on refusal.
///
/// Params:
///   store = Target ECRS `Context`.
///   events = Balanced stream of `ParseEvent` records covering a contiguous byte range.
///   baseOffset = Absolute document byte offset added to every event's offsets.
///   mode = Storage granularity (`compact` by default, or `expanded` to also materialize leaf entities).
///
/// Returns: Newly created root `EntityId`, or `ecrs.registry.invalidEntity` on empty events or allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(root != ecrs.registry.invalidEntity);
/// assert(syntaxNodeOf(store, root).byteLength == 2);
/// assert(tokensOf(store, root, root).length == 1);
/// ---
ecrs.registry.EntityId materializeEvents(ref ecrs.context.Context store, const(ParseEvent)[] events, size_t baseOffset = 0, CstStorageMode mode = CstStorageMode.compact) @trusted {
	return materializeEventsCounted(store, events, baseOffset, mode).root;
}

/// Materializes a balanced `ParseEvent` stream stored inside `tokenBuffer` in place, compacting leaf events directly into `TokenEntry` records and transferring `tokenBuffer` into `DocumentTokens` without allocating a second token buffer.
package(parse) MaterializedRoot materializeEventsInPlaceCounted(ref ecrs.context.Context store, ref fp.dynarray.DynamicArray!TokenEntry tokenBuffer, size_t eventCount, size_t baseOffset = 0, CstStorageMode mode = CstStorageMode.compact, EventFlagsMode flagsMode = EventFlagsMode.compute) @trusted {
	static assert(ParseEvent.sizeof == TokenEntry.sizeof, "ParseEvent and TokenEntry share 16-byte size for in-place compaction");
	static assert(ParseEvent.alignof == TokenEntry.alignof, "ParseEvent and TokenEntry share alignment for in-place compaction");
	MaterializedRoot empty;
	if (eventCount == 0) {
		fp.dynarray.free(tokenBuffer);
		return empty;
	}
	assert(!tokenBuffer.isNull, "in-place tokenBuffer is allocated");
	assert(fp.dynarray.capacity(tokenBuffer) >= eventCount, "in-place tokenBuffer holds all events");

	ScratchInlineBuffers inlineBuffers = void;
	MaterializeScratch scratch;
	initMaterializeScratch(scratch, inlineBuffers);
	scope(exit) freeMaterializeScratch(scratch);
	fp.lifecycle.moveInto(scratch.docTokens.tokens, tokenBuffer);
	if (!populateMaterializeScratch(cast(const(ParseEvent)*) scratch.docTokens.tokens.ptr, eventCount, scratch.docTokens.tokens.ptr, baseOffset, mode, flagsMode, scratch))
		return empty;

	immutable firstEntity = commitMaterializeBatch(store, scratch);
	if (firstEntity == ecrs.registry.invalidEntity) return empty;
	return MaterializedRoot(firstEntity, scratch.nodeCount);
}

/// Materializes a balanced `ParseEvent` stream into ECRS entities and `DocumentTokens` inside `store`, returning both the root `EntityId` and exact materialized entity count.
package(parse) MaterializedRoot materializeEventsCounted(ref ecrs.context.Context store, const(ParseEvent)[] events, size_t baseOffset = 0, CstStorageMode mode = CstStorageMode.compact, EventFlagsMode flagsMode = EventFlagsMode.compute) @trusted {
	MaterializedRoot empty;
	if (events.length == 0) return empty;

	ScratchInlineBuffers inlineBuffers = void;
	MaterializeScratch scratch;
	initMaterializeScratch(scratch, inlineBuffers);
	scope(exit) freeMaterializeScratch(scratch);
	if (!buildMaterializeScratch(events, baseOffset, mode, flagsMode, scratch)) return empty;

	immutable firstEntity = commitMaterializeBatch(store, scratch);
	if (firstEntity == ecrs.registry.invalidEntity) return empty;
	return MaterializedRoot(firstEntity, scratch.nodeCount);
}

/// Stores an owned copy of `source` in `DocumentSource` on `root`.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Document root entity.
///   source = UTF-8 document text to copy.
///   cachedNodeCount = Optional cached CST node count under `root` (`0` when uncached).
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable root = ecrs.context.addEntity(store);
/// assert(setDocumentSource(store, root, "abc"));
/// assert(sourceOf(store, root) == "abc");
/// ---
bool setDocumentSource(ref ecrs.context.Context store, ecrs.registry.EntityId root, const(char)[] source, size_t cachedNodeCount = 0) @trusted {
	assert(root != ecrs.registry.invalidEntity, "root entity must be valid");

	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(source);
	if (copied.isNull) return false;
	DocumentSource component;
	component.text = copied.get;
	component.cachedNodeCount = cachedNodeCount;
	return ecrs.context.setComponent!DocumentSource(store, root, component);
}

/// Appends a diagnostic entity owning `info` to `root`'s `DocumentDiagnostics` relation and optionally links it to `targetNode`.
/// On allocation refusal, frees `info` and returns `invalidEntity`.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Document root entity.
///   info = Diagnostic payload whose ownership transfers into `store`.
///   targetNode = Optional CST node entity linked via `DiagnosticTarget`, or `invalidEntity`.
///
/// Returns: Created diagnostic `EntityId`, or `invalidEntity` on refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import fp.string;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable root = ecrs.context.addEntity(store);
/// DiagnosticInfo info;
/// info.message = fp.string.clone("missing ')'").get;
/// immutable diagEntity = addDiagnosticEntity(store, root, info);
/// assert(diagEntity != ecrs.registry.invalidEntity);
/// assert(diagnosticsOf(store, root).length == 1);
/// ---
ecrs.registry.EntityId addDiagnosticEntity(ref ecrs.context.Context store, ecrs.registry.EntityId root, DiagnosticInfo info, ecrs.registry.EntityId targetNode = ecrs.registry.invalidEntity) @trusted {
	assert(root != ecrs.registry.invalidEntity, "root entity must be valid");

	immutable entity = ecrs.context.addEntity(store);
	if (entity == ecrs.registry.invalidEntity) {
		fp.lifecycle.endLifetime(info);
		return ecrs.registry.invalidEntity;
	}
	if (!ecrs.context.setComponent!DiagnosticInfo(store, entity, info)) {
		cast(void) ecrs.context.removeEntity(store, entity);
		return ecrs.registry.invalidEntity;
	}
	if (targetNode != ecrs.registry.invalidEntity) {
		if (!ecrs.context.setComponent!DiagnosticTarget(store, entity, DiagnosticTarget([targetNode]))) {
			cast(void) ecrs.context.removeEntity(store, entity);
			return ecrs.registry.invalidEntity;
		}
	}
	auto list = ecrs.context.ensureComponent!DocumentDiagnostics(store, root);
	if (list is null || !fp.dynarray.pushBack(list.related, entity)) {
		cast(void) ecrs.context.removeEntity(store, entity);
		return ecrs.registry.invalidEntity;
	}
	return entity;
}

/// Removes every diagnostic entity listed on `root` from `store` and clears `root`'s `DocumentDiagnostics` list.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Document root entity.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable root = ecrs.context.addEntity(store);
/// assert(addDiagnosticEntity(store, root, DiagnosticInfo.init) != ecrs.registry.invalidEntity);
/// clearDiagnostics(store, root);
/// assert(diagnosticsOf(store, root).length == 0);
/// ---
void clearDiagnostics(ref ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	auto list = ecrs.context.findForWriting!DocumentDiagnostics(store, root);
	if (list is null) return;
	foreach (i; 0 .. fp.dynarray.size(list.related))
		cast(void) ecrs.context.removeEntity(store, list.related[i]);
	fp.dynarray.clear(list.related);
}

/// Removes `subtreeRoot` and all of its descendant CST entities from `store` using an explicit worklist, leaving all other entities in `store` untouched.
/// When `hooks.beforeRemove` is non-null, notifies it for each entity immediately before removal.
///
/// Params:
///   store = Target ECRS `Context`.
///   subtreeRoot = Root entity of the subtree to delete.
///   hooks = Optional CST lifecycle callbacks.
///
/// Returns: Number of entities removed.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 1, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(removeSubtree(store, root) == 1);
/// ---
size_t removeSubtree(ref ecrs.context.Context store, ecrs.registry.EntityId subtreeRoot, CstChangeHooks hooks = CstChangeHooks.init) @trusted {
	if (subtreeRoot == ecrs.registry.invalidEntity) return 0;
	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, subtreeRoot)) return 0;

	size_t removed = 0;
	while (fp.dynarray.size(worklist) > 0) {
		immutable current = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		const kids = ecrs.context.findComponent!Children(store, current);
		if (kids !is null) {
			foreach (i; 0 .. fp.dynarray.size(kids.related))
				cast(void) fp.dynarray.pushBack(worklist, kids.related[i]);
		}
		if (hooks.beforeRemove !is null) hooks.beforeRemove(hooks.userData, current);
		if (ecrs.context.removeEntity(store, current)) ++removed;
	}
	return removed;
}

/// Invokes `hooks.onChanged` for `subtreeRoot` and every descendant CST entity using an explicit worklist (no-op when `hooks.onChanged` is null).
///
/// Params:
///   store = ECRS store holding the subtree.
///   subtreeRoot = Root entity of the subtree to notify.
///   hooks = Optional CST lifecycle callbacks.
///
/// Returns: True on success, or false on worklist allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 1, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// size_t seen = 0;
/// static void count(void* data, ecrs.registry.EntityId) @nogc nothrow { ++(*cast(size_t*) data); }
/// assert(notifySubtreeChanged(store, root, CstChangeHooks(null, &count, null, &seen)));
/// assert(seen == 1);
/// ---
bool notifySubtreeChanged(ref const ecrs.context.Context store, ecrs.registry.EntityId subtreeRoot, CstChangeHooks hooks) @trusted {
	if (hooks.onChanged is null || subtreeRoot == ecrs.registry.invalidEntity) return true;
	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, subtreeRoot)) return false;

	while (fp.dynarray.size(worklist) > 0) {
		immutable current = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		hooks.onChanged(hooks.userData, current);
		const kids = ecrs.context.findComponent!Children(store, current);
		if (kids !is null) {
			foreach (i; 0 .. fp.dynarray.size(kids.related)) {
				if (!fp.dynarray.pushBack(worklist, kids.related[i])) return false;
			}
		}
	}
	return true;
}

/// Recomputes `SyntaxNode.startByte` (and `DocumentTokens` offsets, when present) for every entity in the subtree rooted at `root` in a single linear pass.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Subtree root entity.
///   startOffset = Byte offset assigned to `root`.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(recomputeByteOffsets(store, root, 10));
/// assert(spanOf(store, root) == ByteSpan(10, 12));
/// assert(documentTokensOf(store, root)[0].startByte == 10);
/// ---
bool recomputeByteOffsets(ref ecrs.context.Context store, ecrs.registry.EntityId root, size_t startOffset = 0) @trusted {
	if (root == ecrs.registry.invalidEntity) return true;
	const rootNode = ecrs.context.findComponent!SyntaxNode(store, root);
	if (rootNode is null) return true;

	auto docTokens = ecrs.context.findForWriting!DocumentTokens(store, root);
	if (docTokens !is null) {
		immutable delta = cast(ptrdiff_t) startOffset - cast(ptrdiff_t) rootNode.startByte;
		if (delta == 0) return true;
		foreach (i; 0 .. fp.dynarray.size(docTokens.tokens))
			docTokens.tokens[i].startByte = cast(uint)(cast(ptrdiff_t) docTokens.tokens[i].startByte + delta);
		return shiftSubtreeOffsets(store, root, delta, 0);
	}
	return recomputeContiguousChildOffsets(store, root, startOffset);
}

/// Applies `edit` to `source`, returning the updated UTF-8 text or a null `Nullable` on allocation refusal.
///
/// Params:
///   source = Previous UTF-8 text.
///   edit = Byte-range edit to apply (`startByte <= oldEndByte <= source.length`).
///
/// Returns: Updated `fp.string.String`, or null on refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto updated = applySourceEdit("let x = 1;", SourceEdit(8, 9, "42"));
/// assert(!updated.isNull);
/// scope(exit) fp.string.free(updated.get);
/// assert(fp.string.equal(updated.get, "let x = 42;"));
/// ---
std.typecons.Nullable!(fp.string.String) applySourceEdit(const(char)[] source, SourceEdit edit) @trusted {
	assert(edit.startByte <= edit.oldEndByte, "edit startByte does not exceed oldEndByte");
	assert(edit.oldEndByte <= source.length, "edit oldEndByte lies within source");

	fp.string.String output;
	if (!fp.string.append(output, source[0 .. edit.startByte], edit.replacement, source[edit.oldEndByte .. $])) {
		fp.string.free(output);
		return typeof(return).init;
	}
	return typeof(return)(output);
}

/// Locates the narrowest reusable anchor entity in `store` enclosing `edit`, checking balanced delimiters and top-level item boundaries.
///
/// Params:
///   store = ECRS store holding the previous CST.
///   root = Root CST entity of the previous document.
///   grammar = Compiled grammar providing delimiter and top-level metadata.
///   edit = Byte-range edit applied to the document.
///   updatedSource = Full UTF-8 source text after applying `edit`.
///
/// Returns: `ReparseAnchor` describing either an incremental subtree anchor or a full-document fallback.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// immutable rule = parse.grammar.addRule(grammar, "root");
/// parse.grammar.setRuleBody(grammar, rule, parse.grammar.exprLiteral(grammar, "ab"));
/// parse.grammar.setStartRule(grammar, rule);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 2, rule, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, rule, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// immutable anchor = findReparseAnchor(store, root, compiled, SourceEdit(0, 1, "x"), "xb");
/// assert(anchor.isFullReparse);
/// ---
ReparseAnchor findReparseAnchor(ref const ecrs.context.Context store, ecrs.registry.EntityId root, ref const parse.grammar.CompiledGrammar grammar, SourceEdit edit, const(char)[] updatedSource) @trusted {
	ReparseAnchor full;
	full.anchorEntity = root;
	full.ruleId = grammar.startRule;
	full.startByte = 0;
	full.oldEndByte = sourceOf(store, root).length;
	full.newEndByte = updatedSource.length;
	full.isFullReparse = true;
	if (root == ecrs.registry.invalidEntity) return full;

	immutable signedDelta = cast(ptrdiff_t) edit.replacement.length - cast(ptrdiff_t)(edit.oldEndByte - edit.startByte);
	ReparseAnchor best = full;
	ecrs.registry.EntityId current = root;
	size_t depth = 0;
	while (depth < maxCstDepth) {
		++depth;
		const kids = ecrs.context.findComponent!Children(store, current);
		if (kids is null || fp.dynarray.size(kids.related) == 0) break;
		ecrs.registry.EntityId nextChild = ecrs.registry.invalidEntity;
		size_t nextIndex = 0;
		foreach (i; 0 .. fp.dynarray.size(kids.related)) {
			immutable child = kids.related[i];
			immutable span = spanOf(store, child);
			if (span.startByte <= edit.startByte && edit.oldEndByte <= span.endByte && span.endByte > span.startByte) {
				nextChild = child;
				nextIndex = i;
				break;
			}
		}
		if (nextChild == ecrs.registry.invalidEntity) break;
		const childNode = ecrs.context.findComponent!SyntaxNode(store, nextChild);
		immutable childSpan = spanOf(store, nextChild);
		immutable newEnd = cast(size_t)(cast(ptrdiff_t) childSpan.endByte + signedDelta);
		if (childNode !is null && childNode.kind == NodeKind.rule && childNode.ruleId < fp.dynarray.size(grammar.rules) && newEnd <= updatedSource.length) {
			const ruleMeta = &grammar.rules[childNode.ruleId];
			if (ruleMeta.delimiterKind != parse.grammar.DelimiterKind.none && delimitersBalanced(updatedSource[childSpan.startByte .. newEnd], ruleMeta.delimiterKind)) {
				best = ReparseAnchor(nextChild, current, nextIndex, childSpan.startByte, childSpan.endByte, newEnd, childNode.ruleId, false);
			} else if (ruleMeta.layoutScope != parse.grammar.LayoutScopeKind.none && edit.startByte > childSpan.startByte && edit.oldEndByte < childSpan.endByte && indentBalanced(updatedSource, childSpan.startByte, newEnd, grammar.indentPolicy, false)) {
				best = ReparseAnchor(nextChild, current, nextIndex, childSpan.startByte, childSpan.endByte, newEnd, childNode.ruleId, false);
			} else if (ruleMeta.topLevel == parse.grammar.TopLevelPolicy.topLevelItem && edit.startByte > childSpan.startByte && edit.oldEndByte < childSpan.endByte) {
				if (!ruleMeta.isContextDependent || indentBalanced(updatedSource, childSpan.startByte, newEnd, grammar.indentPolicy, true))
					best = ReparseAnchor(nextChild, current, nextIndex, childSpan.startByte, childSpan.endByte, newEnd, childNode.ruleId, false);
			}
		}
		current = nextChild;
	}
	return best;
}

/// Replaces `anchor.anchorEntity` in `store` with `newSubtree`, splicing `DocumentTokens`, deleting only the old anchor's descendants, updating ancestor spans/flags, and preserving every untouched entity's `EntityId`.
/// When `hooks` callbacks are supplied, notifies `beforeRemove` before deleting old anchor entities, `onChanged` for `newSubtree` and modified ancestors, and `onShifted` for untouched shifted siblings.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Document root entity.
///   anchor = Non-full reparse anchor returned by `findReparseAnchor`.
///   newSubtree = Freshly materialized subtree root replacing `anchor.anchorEntity`.
///   updatedSource = Updated document UTF-8 source text.
///   hooks = Optional CST lifecycle callbacks.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[5] initial = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, initial[], 0);
/// immutable oldChild = childrenOf(store, root)[0];
/// immutable ParseEvent[3] replacement = [
/// 	ParseEvent(0, 3, 1, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 3, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 3, 1, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable newChild = materializeEvents(store, replacement[], 0);
/// immutable anchor = ReparseAnchor(oldChild, root, 0, 0, 2, 3, 1, false);
/// assert(replaceSubtreeInStore(store, root, anchor, newChild, "xyz"));
/// assert(childrenOf(store, root)[0] == newChild);
/// ---
bool replaceSubtreeInStore(ref ecrs.context.Context store, ecrs.registry.EntityId root, ReparseAnchor anchor, ecrs.registry.EntityId newSubtree, const(char)[] updatedSource, CstChangeHooks hooks = CstChangeHooks.init) @trusted {
	assert(!anchor.isFullReparse, "replaceSubtreeInStore handles incremental non-root anchors");
	assert(anchor.parentEntity != ecrs.registry.invalidEntity, "incremental anchor has a parent");
	assert(newSubtree != ecrs.registry.invalidEntity, "replacement subtree is valid");

	const oldNodePtr = ecrs.context.findComponent!SyntaxNode(store, anchor.anchorEntity);
	const newNodePtr = ecrs.context.findComponent!SyntaxNode(store, newSubtree);
	if (oldNodePtr is null || newNodePtr is null) return false;
	immutable oldNode = *oldNodePtr;
	immutable newNode = *newNodePtr;
	immutable byteDelta = cast(ptrdiff_t) newNode.byteLength - cast(ptrdiff_t) oldNode.byteLength;
	immutable tokenDelta = cast(ptrdiff_t) newNode.tokenCount - cast(ptrdiff_t) oldNode.tokenCount;

	auto parentKids = ecrs.context.findForWriting!Children(store, anchor.parentEntity);
	if (parentKids is null || anchor.childIndex >= fp.dynarray.size(parentKids.related)) return false;

	if (!spliceSubtreeTokens(store, root, newSubtree, oldNode.firstToken, oldNode.tokenCount, byteDelta)) return false;
	if (!ecrs.context.setComponent!Parent(store, newSubtree, Parent([anchor.parentEntity]))) return false;
	if (oldNode.firstToken != 0 && !shiftSubtreeOffsets(store, newSubtree, 0, cast(ptrdiff_t) oldNode.firstToken)) return false;

	parentKids = ecrs.context.findForWriting!Children(store, anchor.parentEntity);
	parentKids.related[anchor.childIndex] = newSubtree;
	immutable removedCount = removeSubtree(store, anchor.anchorEntity, hooks);

	updateAncestorsAfterReplace(store, root, anchor.parentEntity, byteDelta, tokenDelta, oldNode.flags, newNode.flags, hooks);
	size_t updatedNodeCount = 0;
	const prevDoc = ecrs.context.findComponent!DocumentSource(store, root);
	if (prevDoc !is null && prevDoc.cachedNodeCount >= removedCount)
		updatedNodeCount = prevDoc.cachedNodeCount - removedCount + nodeCount(store, newSubtree);
	if (!setDocumentSource(store, root, updatedSource, updatedNodeCount)) return false;
	if (!shiftOffsetsAfterAnchor(store, root, anchor, byteDelta, tokenDelta, hooks)) return false;
	return notifySubtreeChanged(store, newSubtree, hooks);
}


// --- queries and lossless printing -------------------------------------------

/// Returns the borrowed UTF-8 source slice stored in `DocumentSource` on `root`, or empty if absent.
///
/// Params:
///   store = ECRS store holding the document.
///   root = Document root entity.
///
/// Returns: Borrowed UTF-8 slice of the document source.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable root = ecrs.context.addEntity(store);
/// assert(setDocumentSource(store, root, "hi"));
/// assert(sourceOf(store, root) == "hi");
/// ---
const(char)[] sourceOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return null;
	const doc = ecrs.context.findComponent!DocumentSource(store, root);
	return doc is null ? null : fp.string.slice(doc.text);
}

/// Returns the flat `DocumentTokens` leaf stream stored on `root`, or empty if absent.
///
/// Params:
///   store = ECRS store holding the document.
///   root = Document root entity.
///
/// Returns: Borrowed slice of contiguous `TokenEntry` records.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(documentTokensOf(store, root).length == 1);
/// ---
const(TokenEntry)[] documentTokensOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return null;
	const docTokens = ecrs.context.findComponent!DocumentTokens(store, root);
	return docTokens is null ? null : fp.dynarray.slice(docTokens.tokens);
}

/// Returns the contiguous slice of `root`'s `DocumentTokens` covered by `entity`, or empty if absent.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity owning `DocumentTokens`.
///   entity = Target CST node entity.
///
/// Returns: Borrowed slice of `TokenEntry` records spanning `entity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 3, 2, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// const slice = tokensOf(store, root, root);
/// assert(slice.length == 1);
/// assert(slice[0].ruleId == 2);
/// ---
const(TokenEntry)[] tokensOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId entity) @trusted {
	const allTokens = documentTokensOf(store, root);
	if (allTokens.length == 0 || entity == ecrs.registry.invalidEntity) return null;
	const node = ecrs.context.findComponent!SyntaxNode(store, entity);
	if (node is null) return null;
	immutable endIndex = cast(size_t) node.firstToken + cast(size_t) node.tokenCount;
	if (endIndex > allTokens.length) return null;
	return allTokens[node.firstToken .. endIndex];
}

/// Returns the verbatim UTF-8 slice of `root`'s `DocumentSource` covered by `token`.
///
/// Params:
///   store = ECRS store holding the document.
///   root = Document root entity owning `DocumentSource`.
///   token = Target `TokenEntry`.
///
/// Returns: Borrowed UTF-8 slice for `token`, or empty if out of bounds.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 5, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 5, 1, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(0, 5, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(setDocumentSource(store, root, "hello"));
/// assert(tokenTextOf(store, root, documentTokensOf(store, root)[0]) == "hello");
/// ---
const(char)[] tokenTextOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root, TokenEntry token) @trusted {
	const text = sourceOf(store, root);
	immutable endByte = cast(size_t) token.startByte + cast(size_t) token.byteLength;
	if (endByte > text.length || token.startByte > endByte) return null;
	return text[token.startByte .. endByte];
}

/// Binary-searches `root`'s `DocumentTokens` for the leaf token covering `byteOffset`, returning its index or `fp.pointer.notFound`.
///
/// Params:
///   store = ECRS store holding the document.
///   root = Document root entity owning `DocumentTokens`.
///   byteOffset = Target UTF-8 byte offset.
///
/// Returns: Zero-based index into `documentTokensOf(store, root)`, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(2, 4, 2, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(tokenAtOffset(store, root, 3) == 1);
/// ---
size_t tokenAtOffset(ref const ecrs.context.Context store, ecrs.registry.EntityId root, size_t byteOffset) @trusted {
	const tokens = documentTokensOf(store, root);
	if (tokens.length == 0) return fp.pointer.notFound;
	size_t low = 0;
	size_t high = tokens.length;
	while (low + 1 < high) {
		immutable middle = low + (high - low) / 2;
		if (tokens[middle].startByte <= byteOffset) low = middle;
		else high = middle;
	}
	immutable entry = tokens[low];
	if (entry.startByte <= byteOffset && byteOffset < cast(size_t) entry.startByte + entry.byteLength)
		return low;
	if (entry.startByte == byteOffset && entry.byteLength == 0) return low;
	return fp.pointer.notFound;
}

/// Finds the index in `documentTokensOf(store, root)` of the `occurrence`-th direct (not nested inside any structural child entity) `TokenEntry` under `parent` whose `ruleId == targetRule`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity owning `DocumentTokens`.
///   parent = Structural parent CST entity to inspect.
///   targetRule = Rule id to match.
///   occurrence = Zero-based match index (`0` returns the first match).
///
/// Returns: Index into `documentTokensOf(store, root)`, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 1, 5, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(1, 3, 6, parse.grammar.invalidToken, EventKind.leafToken, 0),
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(findDirectTokenByRule(store, root, root, 6) == 1);
/// ---
size_t findDirectTokenByRule(ref const ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId parent, parse.grammar.RuleId targetRule, size_t occurrence = 0) @trusted {
	if (parent == ecrs.registry.invalidEntity) return fp.pointer.notFound;
	const tokens = documentTokensOf(store, root);
	const parentNode = ecrs.context.findComponent!SyntaxNode(store, parent);
	if (parentNode is null || tokens.length == 0) return fp.pointer.notFound;
	immutable parentEnd = cast(size_t) parentNode.firstToken + parentNode.tokenCount;
	if (parentEnd > tokens.length) return fp.pointer.notFound;

	size_t cursor = parentNode.firstToken;
	size_t seen = 0;
	foreach (child; childrenOf(store, parent)) {
		const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
		if (childNode is null) continue;
		immutable childStart = cast(size_t) childNode.firstToken;
		immutable childEnd = childStart + childNode.tokenCount;
		if (childStart > cursor && childStart <= parentEnd) {
			foreach (index; cursor .. childStart) {
				if (tokens[index].ruleId != targetRule) continue;
				if (seen == occurrence) return index;
				++seen;
			}
		}
		if (childNode.kind == NodeKind.token && childNode.ruleId == targetRule && childNode.tokenCount == 1 && childStart < parentEnd) {
			if (seen == occurrence) return childStart;
			++seen;
		}
		if (childEnd > cursor) cursor = childEnd;
	}
	if (cursor < parentEnd) {
		foreach (index; cursor .. parentEnd) {
			if (tokens[index].ruleId != targetRule) continue;
			if (seen == occurrence) return index;
			++seen;
		}
	}
	return fp.pointer.notFound;
}

/// Returns the `SyntaxNode` component of `entity`, or `SyntaxNode.init` if absent.
///
/// Params:
///   store = ECRS store holding the CST.
///   entity = Target CST node entity.
///
/// Returns: Copy of `entity`'s `SyntaxNode` component.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable node = ecrs.context.addEntity(store);
/// assert(ecrs.context.setComponent!SyntaxNode(store, node, SyntaxNode(0, 4, 0, 0, 0, parse.grammar.invalidToken, NodeKind.token, 0)));
/// assert(syntaxNodeOf(store, node).byteLength == 4);
/// ---
SyntaxNode syntaxNodeOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return SyntaxNode.init;
	const found = ecrs.context.findComponent!SyntaxNode(store, entity);
	return found is null ? SyntaxNode.init : *found;
}

/// Returns the ordered child entities of `entity`, or an empty slice for leaf nodes.
///
/// Params:
///   store = ECRS store holding the CST.
///   entity = Target CST node entity.
///
/// Returns: Borrowed slice of child `EntityId`s.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable entity = ecrs.context.addEntity(store);
/// assert(childrenOf(store, entity).length == 0);
/// ---
const(ecrs.registry.EntityId)[] childrenOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return null;
	const kids = ecrs.context.findComponent!Children(store, entity);
	return kids is null ? null : fp.dynarray.slice(kids.related);
}

/// Returns the parent entity of `entity`, or `invalidEntity` for the root.
///
/// Params:
///   store = ECRS store holding the CST.
///   entity = Target CST node entity.
///
/// Returns: Parent `EntityId`, or `ecrs.registry.invalidEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable entity = ecrs.context.addEntity(store);
/// assert(parentOf(store, entity) == ecrs.registry.invalidEntity);
/// ---
ecrs.registry.EntityId parentOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;
	const up = ecrs.context.findComponent!Parent(store, entity);
	return up is null ? ecrs.registry.invalidEntity : up.related[0];
}

/// Returns the ordered diagnostic entities recorded on `root`.
///
/// Params:
///   store = ECRS store holding the document.
///   root = Document root entity.
///
/// Returns: Borrowed slice of diagnostic `EntityId`s.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable root = ecrs.context.addEntity(store);
/// assert(diagnosticsOf(store, root).length == 0);
/// ---
const(ecrs.registry.EntityId)[] diagnosticsOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return null;
	const list = ecrs.context.findComponent!DocumentDiagnostics(store, root);
	return list is null ? null : fp.dynarray.slice(list.related);
}

/// Returns the named child field id (`field:expr`) attached to `entity`, or `parse.grammar.invalidField`.
///
/// Params:
///   store = ECRS store holding the CST.
///   entity = Target CST node entity.
///
/// Returns: Field id stored on `entity`, or `parse.grammar.invalidField`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.entityToken, 0),
/// 	ParseEvent(0, 0, parse.grammar.invalidRule, 0, EventKind.fieldMark, 0),
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// immutable child = childrenOf(store, root)[0];
/// assert(fieldOf(store, child) == 0);
/// ---
parse.grammar.FieldId fieldOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return parse.grammar.invalidField;
	const node = ecrs.context.findComponent!SyntaxNode(store, entity);
	return node is null ? parse.grammar.invalidField : node.fieldId;
}

/// Returns the `occurrence`-th direct child entity of `parent` labeled with `fieldId`, or `invalidEntity` if absent.
///
/// Params:
///   store = ECRS store holding the CST.
///   parent = Parent CST node entity.
///   fieldId = Named child field id returned by `parse.grammar.findCompiledField`.
///   occurrence = Zero-based match index when a repeated field appears multiple times.
///
/// Returns: Matching child `EntityId`, or `invalidEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.entityToken, 0),
/// 	ParseEvent(0, 0, parse.grammar.invalidRule, 2, EventKind.fieldMark, 0),
/// 	ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(findChildByField(store, root, 2) == childrenOf(store, root)[0]);
/// assert(findChildByField(store, root, 3) == ecrs.registry.invalidEntity);
/// ---
ecrs.registry.EntityId findChildByField(ref const ecrs.context.Context store, ecrs.registry.EntityId parent, parse.grammar.FieldId fieldId, size_t occurrence = 0) @trusted {
	if (parent == ecrs.registry.invalidEntity || fieldId == parse.grammar.invalidField)
		return ecrs.registry.invalidEntity;
	size_t seen = 0;
	foreach (child; childrenOf(store, parent)) {
		const node = ecrs.context.findComponent!SyntaxNode(store, child);
		if (node !is null && node.fieldId == fieldId) {
			if (seen == occurrence) return child;
			++seen;
		}
	}
	return ecrs.registry.invalidEntity;
}

/// Counts direct child entities of `parent` labeled with `fieldId`.
///
/// Params:
///   store = ECRS store holding the CST.
///   parent = Parent CST node entity.
///   fieldId = Named child field id to count.
///
/// Returns: Number of matching direct children.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[6] events = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.entityToken, 0),
/// 	ParseEvent(0, 0, parse.grammar.invalidRule, 0, EventKind.fieldMark, 0),
/// 	ParseEvent(2, 4, 1, parse.grammar.invalidToken, EventKind.entityToken, 0),
/// 	ParseEvent(0, 0, parse.grammar.invalidRule, 0, EventKind.fieldMark, 0),
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(countChildrenByField(store, root, 0) == 2);
/// ---
size_t countChildrenByField(ref const ecrs.context.Context store, ecrs.registry.EntityId parent, parse.grammar.FieldId fieldId) @trusted {
	if (parent == ecrs.registry.invalidEntity || fieldId == parse.grammar.invalidField) return 0;
	size_t count = 0;
	foreach (child; childrenOf(store, parent)) {
		const node = ecrs.context.findComponent!SyntaxNode(store, child);
		if (node !is null && node.fieldId == fieldId) ++count;
	}
	return count;
}

/// Returns the half-open `ByteSpan` covered by `entity`.
///
/// Params:
///   store = ECRS store holding the CST.
///   entity = Target CST node entity.
///
/// Returns: Half-open `ByteSpan(startByte, startByte + byteLength)`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable entity = ecrs.context.addEntity(store);
/// assert(ecrs.context.setComponent!SyntaxNode(store, entity, SyntaxNode(5, 3, 0, 0, 0, parse.grammar.invalidToken, NodeKind.token, 0)));
/// assert(spanOf(store, entity) == ByteSpan(5, 8));
/// ---
ByteSpan spanOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return ByteSpan.init;
	const node = ecrs.context.findComponent!SyntaxNode(store, entity);
	if (node is null) return ByteSpan.init;
	return ByteSpan(node.startByte, node.startByte + node.byteLength);
}

/// Returns the verbatim UTF-8 slice of `root`'s `DocumentSource` spanned by `entity`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity holding `DocumentSource`.
///   entity = Target CST node entity.
///
/// Returns: Borrowed slice of the document source covered by `entity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 5, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 5, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 5, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(setDocumentSource(store, root, "hello"));
/// assert(textOf(store, root, root) == "hello");
/// ---
const(char)[] textOf(ref const ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId entity) @trusted {
	const text = sourceOf(store, root);
	immutable span = spanOf(store, entity);
	if (span.endByte > text.length || span.startByte > span.endByte) return null;
	return text[span.startByte .. span.endByte];
}

/// Reconstructs the verbatim source text from `root`'s `DocumentTokens` (or by walking leaves when `DocumentTokens` is absent).
/// For any valid CST, the returned string equals `sourceOf(store, root)` byte-for-byte.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: Owned `fp.string.String` containing the printed leaves, or null on allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import fp.string;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(2, 4, parse.grammar.invalidRule, 2, EventKind.leafTrivia, 0),
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(setDocumentSource(store, root, "hi  "));
/// auto printed = printLossless(store, root);
/// assert(!printed.isNull);
/// scope(exit) fp.string.free(printed.get);
/// assert(fp.string.equal(printed.get, "hi  "));
/// ---
std.typecons.Nullable!(fp.string.String) printLossless(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	fp.string.String output;
	if (root == ecrs.registry.invalidEntity) return typeof(return)(output);
	const source = sourceOf(store, root);
	const tokens = documentTokensOf(store, root);
	if (tokens.length > 0) {
		foreach (token; tokens) {
			immutable endByte = cast(size_t) token.startByte + token.byteLength;
			if (endByte <= source.length && token.startByte < endByte) {
				if (!fp.string.append(output, source[token.startByte .. endByte])) {
					fp.string.free(output);
					return typeof(return).init;
				}
			}
		}
		return typeof(return)(output);
	}
	return printLosslessFromTree(store, root, source);
}

/// Counts the number of CST entities reachable from `root` through `CstView`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: Total CST entity count in the tree rooted at `root`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 1, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 1, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(nodeCount(store, root) == 1);
/// ---
size_t nodeCount(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return 0;
	const counted = fp.tree.count(CstView(&store), root);
	return counted.isNull ? 0 : counted.get.value;
}

/// Finds the deepest CST entity in `store` whose byte span contains `byteOffset`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///   byteOffset = UTF-8 byte offset within the document.
///
/// Returns: Deepest matching `EntityId`, or `invalidEntity` if `root` is invalid.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[8] events = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// 	ParseEvent(2, 4, 2, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(2, 4, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
/// 	ParseEvent(2, 4, 2, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// immutable second = childrenOf(store, root)[1];
/// assert(nodeAtOffset(store, root, 3) == second);
/// ---
ecrs.registry.EntityId nodeAtOffset(ref const ecrs.context.Context store, ecrs.registry.EntityId root, size_t byteOffset) @trusted {
	if (root == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;
	ecrs.registry.EntityId current = root;
	foreach (step; 0 .. maxCstDepth) {
		const kids = childrenOf(store, current);
		ecrs.registry.EntityId match = ecrs.registry.invalidEntity;
		foreach (child; kids) {
			immutable span = spanOf(store, child);
			if (span.startByte <= byteOffset && byteOffset < span.endByte) {
				match = child;
				break;
			}
			if (span.startByte == byteOffset && span.endByte == byteOffset && match == ecrs.registry.invalidEntity)
				match = child;
		}
		if (match == ecrs.registry.invalidEntity) break;
		current = match;
	}
	return current;
}

/// Validates every CST invariant: ECRS tree integrity via `fp.tree.validateInvariants`, contiguous `DocumentTokens` coverage, structural node byte/token range consistency, and root width matching `DocumentSource`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: True if all invariants hold.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// immutable ParseEvent[3] events = [
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 3, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(0, 3, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
/// ];
/// immutable root = materializeEvents(store, events[], 0);
/// assert(setDocumentSource(store, root, "abc"));
/// assert(validateInvariants(store, root));
/// ---
bool validateInvariants(ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return true;
	if (!ecrs.context.validateInvariants(store)) return false;
	if (!fp.tree.validateInvariants(CstView(&store), root)) return false;
	const rootNode = ecrs.context.findComponent!SyntaxNode(store, root);
	if (rootNode is null) return false;
	const doc = ecrs.context.findComponent!DocumentSource(store, root);
	if (doc !is null && rootNode.byteLength != fp.string.size(doc.text)) return false;

	const docTokens = ecrs.context.findComponent!DocumentTokens(store, root);
	if (docTokens !is null)
		return validateTokenizedTree(store, root, *rootNode, fp.dynarray.slice(docTokens.tokens));
	return validateLegacyTree(store, root, *rootNode);
}


// --- helpers: materialization ------------------------------------------------

static if (size_t.sizeof == 8)
	static assert(SyntaxNode.sizeof == 32, "SyntaxNode stays 32 bytes on 64-bit platforms");

version (WebAssembly)
	private enum size_t inlineScratchNodes = 32;
else
	private enum size_t inlineScratchNodes = 128;

private struct ScratchInlineBuffers {
	SyntaxNode[inlineScratchNodes] nodes = void;
	Parent[inlineScratchNodes] parents = void;
	uint[inlineScratchNodes] counts = void;
}

private struct MaterializeScratch {
	fp.dynarray.DynamicArray!SyntaxNode nodes;
	fp.dynarray.DynamicArray!Parent parents;
	fp.dynarray.DynamicArray!uint childCounts;
	DocumentTokens docTokens;
	size_t nodeCount = 0;
	size_t parentCount = 0;
	SyntaxNode* nodesPtr = null;
	Parent* parentsPtr = null;
	uint* countsPtr = null;
	SyntaxNode* inlineNodesPtr = null;
	Parent* inlineParentsPtr = null;
	uint* inlineCountsPtr = null;
}

private void initMaterializeScratch(ref MaterializeScratch scratch, ref ScratchInlineBuffers inlineBuffers) @trusted {
	scratch.inlineNodesPtr = inlineBuffers.nodes.ptr;
	scratch.inlineParentsPtr = inlineBuffers.parents.ptr;
	scratch.inlineCountsPtr = inlineBuffers.counts.ptr;
}

private void freeMaterializeScratch(ref MaterializeScratch scratch) {
	fp.dynarray.free(scratch.nodes);
	fp.dynarray.free(scratch.parents);
	fp.dynarray.free(scratch.childCounts);
	fp.dynarray.free(scratch.docTokens.tokens);
}

private bool isLeafEntity(EventKind kind, CstStorageMode mode) {
	return kind == EventKind.entityToken || mode == CstStorageMode.expanded;
}

private struct ScratchWriters {
	SyntaxNode* nodesPtr;
	Parent* parentsPtr;
	uint* countsPtr;
	size_t nodeCount;
	size_t parentCount;
	size_t capacity;
	bool usingInline;
	uint lastCompletedEntity = uint.max;
}

pragma(inline, false)
private bool growScratchWriters(ref MaterializeScratch scratch, ref ScratchWriters writers) @trusted {
	immutable nextCap = writers.capacity == 0 ? 16 : writers.capacity * 2;
	if (fp.dynarray.growToSize(scratch.nodes, nextCap) is null) return false;
	if (fp.dynarray.growToSize(scratch.parents, nextCap) is null) return false;
	if (fp.dynarray.growToSize(scratch.childCounts, nextCap) is null) return false;
	if (writers.usingInline) {
		foreach (i; 0 .. writers.nodeCount) {
			scratch.nodes.ptr[i] = writers.nodesPtr[i];
			scratch.childCounts.ptr[i] = writers.countsPtr[i];
		}
		foreach (i; 0 .. writers.parentCount)
			scratch.parents.ptr[i] = writers.parentsPtr[i];
		writers.usingInline = false;
	}
	writers.nodesPtr = scratch.nodes.ptr;
	writers.parentsPtr = scratch.parents.ptr;
	writers.countsPtr = scratch.childCounts.ptr;
	writers.capacity = nextCap;
	return true;
}

pragma(inline, true)
private uint allocScratchEntity(ref MaterializeScratch scratch, ref ScratchWriters writers, bool hasParent, uint parentOffset) @trusted {
	if (writers.nodeCount >= maxCstNodes) return uint.max;
	if (writers.nodeCount >= writers.capacity && !growScratchWriters(scratch, writers)) return uint.max;
	immutable entityOffset = cast(uint) writers.nodeCount++;
	writers.countsPtr[entityOffset] = 0;
	if (hasParent) {
		writers.parentsPtr[writers.parentCount++].related[0] = cast(ecrs.registry.EntityId) parentOffset;
		writers.countsPtr[parentOffset]++;
		writers.nodesPtr[parentOffset].flags |= NodeFlag.hasChildren;
	}
	return entityOffset;
}

private bool finishMaterializeScratch(ref MaterializeScratch scratch, ref ScratchWriters writers, TokenEntry* tokensPtr, uint nextTokenIndex) @trusted {
	cast(void) fp.dynarray.resize(scratch.docTokens.tokens, nextTokenIndex);
	if (writers.nodeCount == 0) {
		if (nextTokenIndex == 0) return false;
		ubyte mergedFlags = NodeFlag.none;
		foreach (i; 0 .. nextTokenIndex)
			mergedFlags |= cast(ubyte)(tokensPtr[i].flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
		immutable synthOffset = allocScratchEntity(scratch, writers, false, 0);
		if (synthOffset == uint.max) return false;
		auto synth = &writers.nodesPtr[synthOffset];
		synth.startByte = tokensPtr[0].startByte;
		synth.byteLength = (tokensPtr[nextTokenIndex - 1].startByte + tokensPtr[nextTokenIndex - 1].byteLength) - tokensPtr[0].startByte;
		synth.firstToken = 0;
		synth.tokenCount = nextTokenIndex;
		synth.ruleId = parse.grammar.invalidRule;
		synth.tokenKind = parse.grammar.invalidToken;
		synth.kind = NodeKind.rule;
		synth.flags = mergedFlags;
		synth.fieldId = parse.grammar.invalidField;
	}
	scratch.nodeCount = writers.nodeCount;
	scratch.parentCount = writers.parentCount;
	scratch.nodesPtr = writers.nodesPtr;
	scratch.parentsPtr = writers.parentsPtr;
	scratch.countsPtr = writers.countsPtr;
	if (!writers.usingInline) {
		cast(void) fp.dynarray.resize(scratch.nodes, writers.nodeCount);
		cast(void) fp.dynarray.resize(scratch.parents, writers.parentCount);
		cast(void) fp.dynarray.resize(scratch.childCounts, writers.nodeCount);
	}
	return true;
}

private static immutable NodeKind[EventKind.max + 1] eventToNodeKind = [
	EventKind.openNode: NodeKind.rule,
	EventKind.closeNode: NodeKind.rule,
	EventKind.leafToken: NodeKind.token,
	EventKind.leafTrivia: NodeKind.trivia,
	EventKind.leafError: NodeKind.error,
	EventKind.leafMissing: NodeKind.missing,
	EventKind.entityToken: NodeKind.token,
	EventKind.fieldMark: NodeKind.rule,
];

private static immutable ubyte[EventKind.max + 1] eventExtraFlags = [
	EventKind.openNode: NodeFlag.none,
	EventKind.closeNode: NodeFlag.none,
	EventKind.leafToken: NodeFlag.none,
	EventKind.leafTrivia: NodeFlag.hasTrivia,
	EventKind.leafError: NodeFlag.hasError,
	EventKind.leafMissing: NodeFlag.hasError,
	EventKind.entityToken: NodeFlag.none,
	EventKind.fieldMark: NodeFlag.none,
];

pragma(inline, true)
private bool appendScratchLeaf(ref MaterializeScratch scratch, ref ScratchWriters writers, TokenEntry* tokensPtr, ref uint nextTokenIndex, ref const ParseEvent event, size_t baseOffset, CstStorageMode mode, bool hasParent, uint parentOffset, ref ubyte parentFlags) @trusted {
	immutable tokenIndex = nextTokenIndex++;
	immutable tokenNodeKind = eventToNodeKind[event.kind];
	immutable tokenFlags = cast(ubyte)(event.flags | eventExtraFlags[event.kind]);
	immutable tokenStart = cast(uint)(baseOffset + event.startByte);
	immutable tokenLen = event.endByte - event.startByte;
	auto tokenSlot = &tokensPtr[tokenIndex];
	tokenSlot.startByte = tokenStart;
	tokenSlot.byteLength = tokenLen;
	tokenSlot.ruleId = event.ruleId;
	tokenSlot.tokenKind = event.tokenKind;
	tokenSlot.kind = tokenNodeKind;
	tokenSlot.flags = tokenFlags;
	parentFlags |= cast(ubyte)(tokenFlags & (NodeFlag.hasError | NodeFlag.hasTrivia));
	if (!isLeafEntity(event.kind, mode)) return true;
	immutable leafOffset = allocScratchEntity(scratch, writers, hasParent, parentOffset);
	if (leafOffset == uint.max) return false;
	auto leaf = &writers.nodesPtr[leafOffset];
	leaf.startByte = tokenStart;
	leaf.byteLength = tokenLen;
	leaf.firstToken = tokenIndex;
	leaf.tokenCount = 1;
	leaf.ruleId = event.ruleId;
	leaf.tokenKind = event.tokenKind;
	leaf.kind = tokenNodeKind;
	leaf.flags = tokenFlags;
	leaf.fieldId = parse.grammar.invalidField;
	writers.lastCompletedEntity = leafOffset;
	return true;
}

private bool buildMaterializeScratch(const(ParseEvent)[] events, size_t baseOffset, CstStorageMode mode, EventFlagsMode flagsMode, ref MaterializeScratch scratch) @trusted {
	if (fp.dynarray.growToSize(scratch.docTokens.tokens, events.length) is null) return false;
	return populateMaterializeScratch(events.ptr, events.length, scratch.docTokens.tokens.ptr, baseOffset, mode, flagsMode, scratch);
}

private bool initScratchWriters(ref MaterializeScratch scratch, size_t hint, ref ScratchWriters writers) @trusted {
	if (hint <= inlineScratchNodes) {
		writers = ScratchWriters(scratch.inlineNodesPtr, scratch.inlineParentsPtr, scratch.inlineCountsPtr, 0, 0, inlineScratchNodes, true, uint.max);
		return true;
	}
	if (fp.dynarray.growToSize(scratch.nodes, hint) is null) return false;
	if (fp.dynarray.growToSize(scratch.parents, hint) is null) return false;
	if (fp.dynarray.growToSize(scratch.childCounts, hint) is null) return false;
	writers = ScratchWriters(scratch.nodes.ptr, scratch.parents.ptr, scratch.childCounts.ptr, 0, 0, hint, false, uint.max);
	return true;
}

private struct CompactOpenStack {
	fp.dynarray.DynamicArray!uint heapFrames;
	fp.dynarray.DynamicArray!ubyte heapFlags;
	uint* framesPtr;
	ubyte* flagsPtr;
	size_t capacity;
	size_t depth;
}

private struct StructuralStep {
	uint nextTokenIndex;
	ubyte topFlags;
	bool ok;
}

pragma(inline, false)
private bool growCompactOpenStack(ref CompactOpenStack stack) @trusted {
	immutable nextCap = stack.capacity * 2 > maxCstDepth ? maxCstDepth : stack.capacity * 2;
	if (nextCap <= stack.capacity) return false;
	immutable wasInline = stack.heapFrames.isNull;
	const oldFrames = stack.framesPtr;
	const oldFlags = stack.flagsPtr;
	if (fp.dynarray.growToSize(stack.heapFrames, nextCap) is null) return false;
	if (fp.dynarray.growToSize(stack.heapFlags, nextCap) is null) return false;
	if (wasInline) {
		foreach (i; 0 .. stack.depth) {
			stack.heapFrames.ptr[i] = oldFrames[i];
			stack.heapFlags.ptr[i] = oldFlags[i];
		}
	}
	stack.framesPtr = stack.heapFrames.ptr;
	stack.flagsPtr = stack.heapFlags.ptr;
	stack.capacity = nextCap;
	return true;
}

pragma(inline, false)
private StructuralStep handleCompactStructural(ref MaterializeScratch scratch, ref ScratchWriters writers, ref CompactOpenStack stack, const(ParseEvent)* eventPtr, TokenEntry* tokensPtr, uint nextTokenIndex, size_t baseOffset, ubyte topFlags) @trusted {
	immutable event = *eventPtr;
	if (event.kind == EventKind.openNode) {
		if (stack.depth >= maxCstDepth) return StructuralStep(nextTokenIndex, topFlags, false);
		if (stack.depth >= stack.capacity && !growCompactOpenStack(stack)) return StructuralStep(nextTokenIndex, topFlags, false);
		immutable hasParent = stack.depth > 0;
		immutable parentOffset = hasParent ? stack.framesPtr[stack.depth - 1] : 0;
		if (hasParent) stack.flagsPtr[stack.depth - 1] = topFlags;
		immutable entityOffset = allocScratchEntity(scratch, writers, hasParent, parentOffset);
		if (entityOffset == uint.max) return StructuralStep(nextTokenIndex, topFlags, false);
		auto slot = &writers.nodesPtr[entityOffset];
		slot.startByte = baseOffset + event.startByte;
		slot.byteLength = event.endByte - event.startByte;
		slot.firstToken = nextTokenIndex;
		slot.tokenCount = 0;
		slot.ruleId = event.ruleId;
		slot.tokenKind = event.tokenKind;
		slot.kind = NodeKind.rule;
		slot.flags = event.flags;
		slot.fieldId = parse.grammar.invalidField;
		stack.framesPtr[stack.depth++] = entityOffset;
		return StructuralStep(nextTokenIndex, event.flags, true);
	}
	if (event.kind == EventKind.closeNode) {
		if (stack.depth == 0) return StructuralStep(nextTokenIndex, topFlags, false);
		immutable closedOffset = stack.framesPtr[--stack.depth];
		auto closed = &writers.nodesPtr[closedOffset];
		closed.byteLength = event.endByte - event.startByte;
		closed.tokenCount = nextTokenIndex - closed.firstToken;
		immutable mergedFlags = cast(ubyte)(closed.flags | topFlags | event.flags);
		closed.flags = mergedFlags;
		writers.lastCompletedEntity = closedOffset;
		immutable nextFlags = stack.depth > 0
			? cast(ubyte)(stack.flagsPtr[stack.depth - 1] | (mergedFlags & (NodeFlag.hasError | NodeFlag.hasTrivia)))
			: topFlags;
		return StructuralStep(nextTokenIndex, nextFlags, true);
	}
	if (event.kind == EventKind.fieldMark) {
		if (writers.lastCompletedEntity != uint.max)
			writers.nodesPtr[writers.lastCompletedEntity].fieldId = event.tokenKind;
		return StructuralStep(nextTokenIndex, topFlags, true);
	}
	immutable hasParent = stack.depth > 0;
	immutable parentOffset = hasParent ? stack.framesPtr[stack.depth - 1] : 0;
	if (!appendScratchLeaf(scratch, writers, tokensPtr, nextTokenIndex, event, baseOffset, CstStorageMode.compact, hasParent, parentOffset, topFlags))
		return StructuralStep(nextTokenIndex, topFlags, false);
	return StructuralStep(nextTokenIndex, topFlags, true);
}

pragma(inline, true)
private ulong loadU64Raw(const(void)* ptr) @trusted {
	ulong word = void;
	(cast(ubyte*) &word)[0 .. 8] = (cast(const(ubyte)*) ptr)[0 .. 8];
	return word;
}

pragma(inline, true)
private void storeU64Raw(void* ptr, ulong word) @trusted {
	(cast(ubyte*) ptr)[0 .. 8] = (cast(const(ubyte)*) &word)[0 .. 8];
}

static assert(ParseEvent.sizeof == 16, "ParseEvent is 16 bytes");
static assert(TokenEntry.sizeof == 16, "TokenEntry is 16 bytes");
static assert(ParseEvent.startByte.offsetof == 0, "ParseEvent.startByte at offset 0");
static assert(TokenEntry.startByte.offsetof == 0, "TokenEntry.startByte at offset 0");
static assert(ParseEvent.endByte.offsetof == 4, "ParseEvent.endByte at offset 4");
static assert(TokenEntry.byteLength.offsetof == 4, "TokenEntry.byteLength at offset 4");
static assert(ParseEvent.ruleId.offsetof == 8, "ParseEvent.ruleId at offset 8");
static assert(TokenEntry.ruleId.offsetof == 8, "TokenEntry.ruleId at offset 8");
static assert(ParseEvent.tokenKind.offsetof == 12, "ParseEvent.tokenKind at offset 12");
static assert(TokenEntry.tokenKind.offsetof == 12, "TokenEntry.tokenKind at offset 12");
static assert(ParseEvent.kind.offsetof == 14, "ParseEvent.kind at offset 14");
static assert(TokenEntry.kind.offsetof == 14, "TokenEntry.kind at offset 14");
static assert(ParseEvent.flags.offsetof == 15, "ParseEvent.flags at offset 15");
static assert(TokenEntry.flags.offsetof == 15, "TokenEntry.flags at offset 15");

private bool populateCompactPrecomputed(const(ParseEvent)* eventsPtr, size_t eventCount, TokenEntry* tokensPtr, ref MaterializeScratch scratch, ref ScratchWriters writers, ref CompactOpenStack stack) @trusted {
	const(ParseEvent)* eventCursor = eventsPtr;
	const(ParseEvent)* eventEnd = eventsPtr + eventCount;
	TokenEntry* tokenCursor = tokensPtr;
	ubyte topFlags = NodeFlag.none;
	ulong accHigh = 0;

	while (eventCursor < eventEnd) {
		immutable highWord = loadU64Raw((cast(const(ubyte)*) eventCursor) + 8);
		immutable kind = cast(ubyte)(highWord >> 48);
		if (cast(uint)(kind - EventKind.leafToken) <= cast(uint)(EventKind.leafMissing - EventKind.leafToken)) {
			immutable lowWord = loadU64Raw(eventCursor);
			storeU64Raw(tokenCursor, lowWord - (lowWord << 32));
			storeU64Raw((cast(ubyte*) tokenCursor) + 8, highWord - (1UL << 48));
			accHigh |= highWord;
			++tokenCursor;
			++eventCursor;
			continue;
		}
		topFlags = cast(ubyte)(topFlags | ((accHigh >> 56) & (NodeFlag.hasError | NodeFlag.hasTrivia)));
		accHigh = 0;
		if (kind == EventKind.openNode && stack.depth < stack.capacity && writers.nodeCount < writers.capacity) {
			immutable depth = stack.depth;
			immutable entityOffset = cast(uint) writers.nodeCount++;
			writers.countsPtr[entityOffset] = 0;
			if (depth > 0) {
				immutable parentOffset = stack.framesPtr[depth - 1];
				stack.flagsPtr[depth - 1] = topFlags;
				writers.parentsPtr[writers.parentCount++].related[0] = cast(ecrs.registry.EntityId) parentOffset;
				writers.countsPtr[parentOffset]++;
				writers.nodesPtr[parentOffset].flags |= NodeFlag.hasChildren;
			}
			immutable eventFlags = cast(ubyte)(highWord >> 56);
			auto slot = &writers.nodesPtr[entityOffset];
			slot.startByte = eventCursor.startByte;
			slot.byteLength = eventCursor.endByte - eventCursor.startByte;
			slot.firstToken = cast(uint)(tokenCursor - tokensPtr);
			slot.tokenCount = 0;
			slot.ruleId = eventCursor.ruleId;
			slot.tokenKind = eventCursor.tokenKind;
			slot.kind = NodeKind.rule;
			slot.flags = eventFlags;
			slot.fieldId = parse.grammar.invalidField;
			stack.framesPtr[depth] = entityOffset;
			stack.depth = depth + 1;
			topFlags = eventFlags;
			++eventCursor;
			continue;
		}
		if (kind == EventKind.closeNode && stack.depth > 0) {
			immutable depth = stack.depth - 1;
			stack.depth = depth;
			writers.lastCompletedEntity = stack.framesPtr[depth];
			auto closed = &writers.nodesPtr[writers.lastCompletedEntity];
			closed.byteLength = eventCursor.endByte - eventCursor.startByte;
			closed.tokenCount = cast(uint)(tokenCursor - tokensPtr) - closed.firstToken;
			immutable mergedFlags = cast(ubyte)(closed.flags | topFlags | cast(ubyte)(highWord >> 56));
			closed.flags = mergedFlags;
			if (depth > 0) topFlags = cast(ubyte)(stack.flagsPtr[depth - 1] | (mergedFlags & (NodeFlag.hasError | NodeFlag.hasTrivia)));
			++eventCursor;
			continue;
		}
		immutable step = handleCompactStructural(scratch, writers, stack, eventCursor, tokensPtr, cast(uint)(tokenCursor - tokensPtr), 0, topFlags);
		if (!step.ok) return false;
		tokenCursor = tokensPtr + step.nextTokenIndex;
		topFlags = step.topFlags;
		++eventCursor;
	}
	if (stack.depth != 0) return false;
	return finishMaterializeScratch(scratch, writers, tokensPtr, cast(uint)(tokenCursor - tokensPtr));
}

private bool populateCompactFast(const(ParseEvent)* eventsPtr, size_t eventCount, TokenEntry* tokensPtr, size_t baseOffset, EventFlagsMode flagsMode, ref MaterializeScratch scratch) @trusted {
	static assert(EventKind.leafToken - 1 == NodeKind.token, "EventKind.leafToken maps directly to NodeKind.token");
	static assert(EventKind.leafTrivia - 1 == NodeKind.trivia, "EventKind.leafTrivia maps directly to NodeKind.trivia");
	static assert(EventKind.leafError - 1 == NodeKind.error, "EventKind.leafError maps directly to NodeKind.error");
	static assert(EventKind.leafMissing - 1 == NodeKind.missing, "EventKind.leafMissing maps directly to NodeKind.missing");

	immutable hint = eventCount >= 64 ? eventCount / 15 + 32 : 16;
	ScratchWriters writers;
	if (!initScratchWriters(scratch, hint, writers)) return false;

	uint[64] inlineFrames = void;
	ubyte[64] inlineFlags = void;
	inlineFrames[0] = 0;
	inlineFlags[0] = 0;
	CompactOpenStack stack;
	stack.framesPtr = inlineFrames.ptr;
	stack.flagsPtr = inlineFlags.ptr;
	stack.capacity = inlineFrames.length;
	scope(exit) {
		fp.dynarray.free(stack.heapFrames);
		fp.dynarray.free(stack.heapFlags);
	}

	version (LittleEndian) {
		if (baseOffset == 0 && flagsMode == EventFlagsMode.precomputed)
			return populateCompactPrecomputed(eventsPtr, eventCount, tokensPtr, scratch, writers, stack);
	}

	immutable baseOff = cast(uint) baseOffset;
	const(ParseEvent)* eventCursor = eventsPtr;
	const(ParseEvent)* eventEnd = eventsPtr + eventCount;
	TokenEntry* tokenCursor = tokensPtr;
	ubyte topFlags = NodeFlag.none;

	while (eventCursor < eventEnd) {
		immutable kind = eventCursor.kind;
		if (kind >= EventKind.leafToken && kind <= EventKind.leafMissing) {
			immutable start = eventCursor.startByte;
			immutable end = eventCursor.endByte;
			immutable ruleId = eventCursor.ruleId;
			immutable tokKind = eventCursor.tokenKind;
			immutable extra = kind == EventKind.leafToken ? NodeFlag.none : (kind == EventKind.leafTrivia ? NodeFlag.hasTrivia : NodeFlag.hasError);
			immutable flags = cast(ubyte)(eventCursor.flags | extra);
			tokenCursor.startByte = baseOff + start;
			tokenCursor.byteLength = end - start;
			tokenCursor.ruleId = ruleId;
			tokenCursor.tokenKind = tokKind;
			tokenCursor.kind = cast(NodeKind)(kind - 1);
			tokenCursor.flags = flags;
			++tokenCursor;
			++eventCursor;
			topFlags |= cast(ubyte)(flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
			continue;
		}
		immutable step = handleCompactStructural(scratch, writers, stack, eventCursor, tokensPtr, cast(uint)(tokenCursor - tokensPtr), baseOffset, topFlags);
		if (!step.ok) return false;
		tokenCursor = tokensPtr + step.nextTokenIndex;
		topFlags = step.topFlags;
		++eventCursor;
	}
	if (stack.depth != 0) return false;
	return finishMaterializeScratch(scratch, writers, tokensPtr, cast(uint)(tokenCursor - tokensPtr));
}

private bool populateMaterializeScratch(const(ParseEvent)* eventsPtr, size_t eventCount, TokenEntry* tokensPtr, size_t baseOffset, CstStorageMode mode, EventFlagsMode flagsMode, ref MaterializeScratch scratch) @trusted {
	if (mode == CstStorageMode.compact)
		return populateCompactFast(eventsPtr, eventCount, tokensPtr, baseOffset, flagsMode, scratch);
	immutable hint = eventCount + 16;
	ScratchWriters writers;
	if (!initScratchWriters(scratch, hint, writers)) return false;

	uint[maxCstDepth] openFrames = void;
	ubyte[maxCstDepth] openFlags = void;
	size_t stackDepth = 0;
	uint nextTokenIndex = 0;
	ubyte topFlags = NodeFlag.none;

	foreach (eventIndex; 0 .. eventCount) {
		immutable event = eventsPtr[eventIndex];
		immutable kind = event.kind;
		if (kind == EventKind.fieldMark) {
			if (writers.lastCompletedEntity != uint.max)
				writers.nodesPtr[writers.lastCompletedEntity].fieldId = event.tokenKind;
		} else if (kind >= EventKind.leafToken) {
			immutable hasParent = stackDepth > 0;
			immutable parentOffset = hasParent ? openFrames[stackDepth - 1] : 0;
			if (!appendScratchLeaf(scratch, writers, tokensPtr, nextTokenIndex, event, baseOffset, mode, hasParent, parentOffset, topFlags))
				return false;
		} else if (kind == EventKind.openNode) {
			if (stackDepth >= maxCstDepth) return false;
			immutable hasParent = stackDepth > 0;
			immutable parentOffset = hasParent ? openFrames[stackDepth - 1] : 0;
			if (hasParent) openFlags[stackDepth - 1] = topFlags;
			immutable entityOffset = allocScratchEntity(scratch, writers, hasParent, parentOffset);
			if (entityOffset == uint.max) return false;
			auto slot = &writers.nodesPtr[entityOffset];
			slot.startByte = baseOffset + event.startByte;
			slot.byteLength = event.endByte - event.startByte;
			slot.firstToken = nextTokenIndex;
			slot.tokenCount = 0;
			slot.ruleId = event.ruleId;
			slot.tokenKind = event.tokenKind;
			slot.kind = NodeKind.rule;
			slot.flags = event.flags;
			slot.fieldId = parse.grammar.invalidField;
			openFrames[stackDepth++] = entityOffset;
			topFlags = event.flags;
		} else {
			if (stackDepth == 0) return false;
			immutable closedOffset = openFrames[--stackDepth];
			auto closed = &writers.nodesPtr[closedOffset];
			closed.byteLength = event.endByte - event.startByte;
			closed.tokenCount = nextTokenIndex - closed.firstToken;
			immutable mergedFlags = cast(ubyte)(closed.flags | topFlags | event.flags);
			closed.flags = mergedFlags;
			writers.lastCompletedEntity = closedOffset;
			if (stackDepth > 0)
				topFlags = cast(ubyte)(openFlags[stackDepth - 1] | (mergedFlags & (NodeFlag.hasError | NodeFlag.hasTrivia)));
		}
	}
	if (stackDepth != 0) return false;
	return finishMaterializeScratch(scratch, writers, tokensPtr, nextTokenIndex);
}

private bool attachAllChildren(ref ecrs.context.Context store, ecrs.registry.EntityId firstEntity, ecrs.registry.ComponentId childrenId, ref const MaterializeScratch scratch) @trusted {
	immutable totalEntities = scratch.nodeCount;
	if (totalEntities <= 1) return true;
	ecrs.registry.EntityId*[128] inlineCursors = void;
	inlineCursors[0] = null;
	fp.dynarray.DynamicArray!(ecrs.registry.EntityId*) heapCursors;
	scope(exit) fp.dynarray.free(heapCursors);
	ecrs.registry.EntityId** cursorsPtr = inlineCursors.ptr;
	if (totalEntities > inlineCursors.length) {
		if (fp.dynarray.growToSize(heapCursors, totalEntities) is null) return false;
		cursorsPtr = heapCursors.ptr;
	}

	const countsPtr = scratch.countsPtr;
	foreach (entityOffset; 0 .. totalEntities) {
		immutable count = countsPtr[entityOffset];
		if (count == 0) continue;
		immutable parentEntity = cast(ecrs.registry.EntityId)(firstEntity + entityOffset);
		auto kidsPtr = cast(Children*) ecrs.context.addComponent(store, parentEntity, childrenId, Children.sizeof);
		if (kidsPtr is null || fp.dynarray.growToSize(kidsPtr.related, count) is null) return false;
		cursorsPtr[entityOffset] = kidsPtr.related.ptr;
	}
	const parentsPtr = scratch.parentsPtr;
	foreach (i; 0 .. totalEntities - 1) {
		immutable parentOffset = parentsPtr[i].related[0] - firstEntity;
		*cursorsPtr[parentOffset]++ = cast(ecrs.registry.EntityId)(firstEntity + 1 + i);
	}
	return true;
}

private ecrs.registry.EntityId commitMaterializeBatch(ref ecrs.context.Context store, ref MaterializeScratch scratch) @trusted {
	immutable syntaxId = ecrs.registry.componentId!SyntaxNode();
	immutable parentId = ecrs.registry.componentId!Parent();
	immutable childrenId = ecrs.registry.componentId!Children();
	if (syntaxId == fp.pointer.notFound || parentId == fp.pointer.notFound || childrenId == fp.pointer.notFound)
		return ecrs.registry.invalidEntity;

	immutable totalEntities = scratch.nodeCount;
	immutable firstEntity = ecrs.context.addEntities(store, totalEntities);
	if (firstEntity == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;

	// Convert relative parent offsets to absolute EntityIds before bulk addComponents.
	if (totalEntities > 1) {
		auto parentsPtr = scratch.parentsPtr;
		foreach (i; 0 .. totalEntities - 1)
			parentsPtr[i].related[0] = cast(ecrs.registry.EntityId)(firstEntity + parentsPtr[i].related[0]);
	}

	const nodesSlice = scratch.nodesPtr[0 .. totalEntities];
	const parentsSlice = scratch.parentsPtr[0 .. scratch.parentCount];
	immutable childrenFirst = childrenId > syntaxId && childrenId > parentId;
	if (childrenFirst && !attachAllChildren(store, firstEntity, childrenId, scratch)) {
		rollbackEntities(store, firstEntity, totalEntities);
		return ecrs.registry.invalidEntity;
	}
	bool wroteBulk = false;
	if (parentId > syntaxId) {
		wroteBulk = (totalEntities <= 1 || ecrs.context.addComponents!Parent(store, cast(ecrs.registry.EntityId)(firstEntity + 1), parentsSlice))
			&& ecrs.context.addComponents!SyntaxNode(store, firstEntity, nodesSlice);
	} else {
		wroteBulk = ecrs.context.addComponents!SyntaxNode(store, firstEntity, nodesSlice)
			&& (totalEntities <= 1 || ecrs.context.addComponents!Parent(store, cast(ecrs.registry.EntityId)(firstEntity + 1), parentsSlice));
	}
	if (!wroteBulk || (!childrenFirst && !attachAllChildren(store, firstEntity, childrenId, scratch))) {
		rollbackEntities(store, firstEntity, totalEntities);
		return ecrs.registry.invalidEntity;
	}
	DocumentTokens movedTokens;
	fp.lifecycle.moveInto(movedTokens, scratch.docTokens);
	if (!ecrs.context.setComponent!DocumentTokens(store, firstEntity, movedTokens)) {
		rollbackEntities(store, firstEntity, totalEntities);
		return ecrs.registry.invalidEntity;
	}
	return firstEntity;
}

private void rollbackEntities(ref ecrs.context.Context store, ecrs.registry.EntityId firstEntity, size_t count) @trusted {
	foreach_reverse (offset; 0 .. count)
		cast(void) ecrs.context.removeEntity(store, cast(ecrs.registry.EntityId)(firstEntity + offset));
}


// --- helpers: incremental replacement and offsets ----------------------------

private bool spliceSubtreeTokens(ref ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId newSubtree, uint oldFirstToken, uint oldTokenCount, ptrdiff_t byteDelta) @trusted {
	auto rootTokens = ecrs.context.findForWriting!DocumentTokens(store, root);
	const subTokens = ecrs.context.findComponent!DocumentTokens(store, newSubtree);
	if (rootTokens is null || subTokens is null) return true;

	immutable oldLen = fp.dynarray.size(rootTokens.tokens);
	immutable newCount = fp.dynarray.size(subTokens.tokens);
	immutable oldTailStart = cast(size_t) oldFirstToken + oldTokenCount;
	if (oldTailStart > oldLen) return false;
	immutable tailCount = oldLen - oldTailStart;
	immutable newTailStart = cast(size_t) oldFirstToken + newCount;
	immutable newLen = newTailStart + tailCount;

	if (newLen > oldLen && fp.dynarray.growToSize(rootTokens.tokens, newLen) is null) return false;
	// Re-fetch subTokens after rootTokens growth in case storage pages relocated.
	const freshSub = ecrs.context.findComponent!DocumentTokens(store, newSubtree);
	auto target = rootTokens.tokens.ptr;
	if (newTailStart > oldTailStart) {
		foreach_reverse (i; 0 .. tailCount) {
			auto moved = target[oldTailStart + i];
			moved.startByte = cast(uint)(cast(ptrdiff_t) moved.startByte + byteDelta);
			target[newTailStart + i] = moved;
		}
	} else if (newTailStart < oldTailStart) {
		foreach (i; 0 .. tailCount) {
			auto moved = target[oldTailStart + i];
			moved.startByte = cast(uint)(cast(ptrdiff_t) moved.startByte + byteDelta);
			target[newTailStart + i] = moved;
		}
	} else if (byteDelta != 0) {
		foreach (i; 0 .. tailCount)
			target[newTailStart + i].startByte = cast(uint)(cast(ptrdiff_t) target[newTailStart + i].startByte + byteDelta);
	}
	const sourcePtr = freshSub.tokens.ptr;
	foreach (i; 0 .. newCount)
		target[oldFirstToken + i] = sourcePtr[i];
	if (newLen < oldLen) cast(void) fp.dynarray.resize(rootTokens.tokens, newLen);
	cast(void) ecrs.context.removeComponent!DocumentTokens(store, newSubtree);
	return true;
}

private bool shiftSubtreeOffsets(ref ecrs.context.Context store, ecrs.registry.EntityId subtreeRoot, ptrdiff_t byteDelta, ptrdiff_t tokenDelta) @trusted {
	if (byteDelta == 0 && tokenDelta == 0) return true;
	immutable syntaxId = ecrs.registry.componentId!SyntaxNode();
	immutable childrenId = ecrs.registry.componentId!Children();
	if (syntaxId == fp.pointer.notFound || childrenId == fp.pointer.notFound) return false;

	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, subtreeRoot)) return false;
	while (fp.dynarray.size(worklist) > 0) {
		immutable entity = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		auto nodePtr = cast(SyntaxNode*) ecrs.context.findForWriting(store, entity, syntaxId, SyntaxNode.sizeof);
		if (nodePtr !is null) {
			nodePtr.startByte = cast(size_t)(cast(ptrdiff_t) nodePtr.startByte + byteDelta);
			nodePtr.firstToken = cast(uint)(cast(ptrdiff_t) nodePtr.firstToken + tokenDelta);
		}
		const kidsComp = cast(const(Children)*) ecrs.context.findComponent(store, entity, childrenId, Children.sizeof);
		if (kidsComp !is null) {
			foreach (child; fp.dynarray.slice(kidsComp.related))
				if (!fp.dynarray.pushBack(worklist, child)) return false;
		}
	}
	return true;
}

private bool shiftOffsetsAfterAnchor(ref ecrs.context.Context store, ecrs.registry.EntityId root, ReparseAnchor anchor, ptrdiff_t byteDelta, ptrdiff_t tokenDelta, CstChangeHooks hooks) @trusted {
	if (byteDelta == 0 && tokenDelta == 0) return true;
	immutable syntaxId = ecrs.registry.componentId!SyntaxNode();
	immutable childrenId = ecrs.registry.componentId!Children();
	if (syntaxId == fp.pointer.notFound || childrenId == fp.pointer.notFound) return false;

	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);
	ecrs.registry.EntityId currentParent = anchor.parentEntity;
	size_t currentChildIndex = anchor.childIndex;
	foreach (level; 0 .. maxCstDepth) {
		if (currentParent == ecrs.registry.invalidEntity) break;
		const kidsComp = cast(const(Children)*) ecrs.context.findComponent(store, currentParent, childrenId, Children.sizeof);
		if (kidsComp !is null) {
			const kids = fp.dynarray.slice(kidsComp.related);
			foreach (i; currentChildIndex + 1 .. kids.length)
				if (!fp.dynarray.pushBack(worklist, kids[i])) return false;
		}
		if (currentParent == root) break;
		immutable grandParent = parentOf(store, currentParent);
		if (grandParent == ecrs.registry.invalidEntity) break;
		const grandKidsComp = cast(const(Children)*) ecrs.context.findComponent(store, grandParent, childrenId, Children.sizeof);
		if (grandKidsComp is null) break;
		const grandKids = fp.dynarray.slice(grandKidsComp.related);
		size_t foundIndex = grandKids.length;
		foreach (i, entry; grandKids) {
			if (entry == currentParent) {
				foundIndex = i;
				break;
			}
		}
		currentParent = grandParent;
		currentChildIndex = foundIndex;
	}
	while (fp.dynarray.size(worklist) > 0) {
		immutable entity = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		auto nodePtr = cast(SyntaxNode*) ecrs.context.findForWriting(store, entity, syntaxId, SyntaxNode.sizeof);
		if (nodePtr !is null) {
			nodePtr.startByte = cast(size_t)(cast(ptrdiff_t) nodePtr.startByte + byteDelta);
			nodePtr.firstToken = cast(uint)(cast(ptrdiff_t) nodePtr.firstToken + tokenDelta);
			if (hooks.onShifted !is null) hooks.onShifted(hooks.userData, entity);
		}
		const kidsComp = cast(const(Children)*) ecrs.context.findComponent(store, entity, childrenId, Children.sizeof);
		if (kidsComp !is null) {
			foreach (child; fp.dynarray.slice(kidsComp.related))
				if (!fp.dynarray.pushBack(worklist, child)) return false;
		}
	}
	return true;
}

private void updateAncestorsAfterReplace(ref ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId start, ptrdiff_t byteDelta, ptrdiff_t tokenDelta, ubyte oldFlags, ubyte newFlags, CstChangeHooks hooks) @trusted {
	immutable needFlagRecompute = ((oldFlags & (NodeFlag.hasError | NodeFlag.hasTrivia)) & ~(newFlags & (NodeFlag.hasError | NodeFlag.hasTrivia))) != 0;
	const docTokens = documentTokensOf(store, root);
	ecrs.registry.EntityId current = start;
	foreach (step; 0 .. maxCstDepth) {
		if (current == ecrs.registry.invalidEntity) break;
		auto node = ecrs.context.findForWriting!SyntaxNode(store, current);
		if (node !is null) {
			node.byteLength = cast(uint)(cast(ptrdiff_t) node.byteLength + byteDelta);
			node.tokenCount = cast(uint)(cast(ptrdiff_t) node.tokenCount + tokenDelta);
			if (needFlagRecompute) {
				ubyte merged = NodeFlag.none;
				foreach (child; childrenOf(store, current)) {
					const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
					if (childNode !is null) merged |= cast(ubyte)(childNode.flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
				}
				if (docTokens.length > 0 && cast(size_t) node.firstToken + node.tokenCount <= docTokens.length) {
					foreach (token; docTokens[node.firstToken .. node.firstToken + node.tokenCount])
						merged |= cast(ubyte)(token.flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
				}
				node.flags = cast(ubyte)((node.flags & ~(NodeFlag.hasError | NodeFlag.hasTrivia)) | merged);
			} else {
				node.flags |= cast(ubyte)(newFlags & (NodeFlag.hasError | NodeFlag.hasTrivia));
			}
		}
		if (hooks.onChanged !is null) hooks.onChanged(hooks.userData, current);
		current = parentOf(store, current);
	}
}

private bool recomputeContiguousChildOffsets(ref ecrs.context.Context store, ecrs.registry.EntityId root, size_t startOffset) @trusted {
	struct Frame {
		ecrs.registry.EntityId entity;
		size_t offset;
	}
	fp.dynarray.DynamicArray!Frame worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, Frame(root, startOffset))) return false;
	while (fp.dynarray.size(worklist) > 0) {
		immutable frame = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		auto nodePtr = ecrs.context.findForWriting!SyntaxNode(store, frame.entity);
		if (nodePtr !is null) nodePtr.startByte = frame.offset;
		const kids = ecrs.context.findComponent!Children(store, frame.entity);
		if (kids is null || fp.dynarray.size(kids.related) == 0) continue;
		size_t childOffset = frame.offset;
		immutable baseLen = fp.dynarray.size(worklist);
		foreach (i; 0 .. fp.dynarray.size(kids.related)) {
			immutable child = kids.related[i];
			const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
			if (!fp.dynarray.pushBack(worklist, Frame(child, childOffset))) return false;
			if (childNode !is null) childOffset += childNode.byteLength;
		}
		reverseFrames(fp.dynarray.slice(worklist)[baseLen .. $]);
	}
	return true;
}

private void reverseFrames(F)(F[] items) {
	size_t left = 0;
	size_t right = items.length;
	while (left + 1 < right) {
		--right;
		immutable saved = items[left];
		items[left] = items[right];
		items[right] = saved;
		++left;
	}
}


// --- helpers: printing, validation, and balanced delimiters ------------------

private std.typecons.Nullable!(fp.string.String) printLosslessFromTree(ref const ecrs.context.Context store, ecrs.registry.EntityId root, const(char)[] source) @trusted {
	fp.string.String output;
	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, root)) return typeof(return).init;

	while (fp.dynarray.size(worklist) > 0) {
		immutable entity = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		const kids = childrenOf(store, entity);
		if (kids.length > 0) {
			foreach_reverse (child; kids) {
				if (!fp.dynarray.pushBack(worklist, child)) {
					fp.string.free(output);
					return typeof(return).init;
				}
			}
			continue;
		}
		immutable span = spanOf(store, entity);
		if (span.endByte <= source.length && span.startByte < span.endByte) {
			if (!fp.string.append(output, source[span.startByte .. span.endByte])) {
				fp.string.free(output);
				return typeof(return).init;
			}
		}
	}
	return typeof(return)(output);
}

private bool nodeMatchesTokenSlice(SyntaxNode node, const(TokenEntry)[] tokens) {
	immutable tokenEnd = cast(size_t) node.firstToken + node.tokenCount;
	if (tokenEnd > tokens.length) return false;
	if (node.tokenCount == 0) return node.byteLength == 0;
	immutable firstTok = tokens[node.firstToken];
	immutable lastTok = tokens[tokenEnd - 1];
	return firstTok.startByte == node.startByte && cast(size_t) lastTok.startByte + lastTok.byteLength == node.startByte + node.byteLength;
}

private bool validateTokenizedTree(ref const ecrs.context.Context store, ecrs.registry.EntityId root, SyntaxNode rootNode, const(TokenEntry)[] tokens) @trusted {
	if (tokens.length == 0) {
		if (rootNode.byteLength != 0) return false;
	} else {
		if (tokens[0].startByte != rootNode.startByte) return false;
		size_t cursor = rootNode.startByte;
		foreach (token; tokens) {
			if (token.startByte != cursor) return false;
			cursor += token.byteLength;
		}
		if (cursor != rootNode.startByte + rootNode.byteLength) return false;
	}
	if (!nodeMatchesTokenSlice(rootNode, tokens)) return false;

	struct CheckFrame {
		ecrs.registry.EntityId entity;
		size_t nextChild;
		size_t byteCursor;
		size_t byteEnd;
		size_t tokenCursor;
		size_t tokenEnd;
	}
	CheckFrame[maxCstDepth] stack;
	size_t depth = 1;
	stack[0] = CheckFrame(root, 0, rootNode.startByte, rootNode.startByte + rootNode.byteLength, rootNode.firstToken, cast(size_t) rootNode.firstToken + rootNode.tokenCount);
	while (depth > 0) {
		auto frame = &stack[depth - 1];
		const kids = childrenOf(store, frame.entity);
		if (frame.nextChild >= kids.length) {
			--depth;
			continue;
		}
		immutable child = kids[frame.nextChild++];
		const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
		if (childNode is null || !nodeMatchesTokenSlice(*childNode, tokens)) return false;
		immutable childByteEnd = childNode.startByte + childNode.byteLength;
		immutable childTokEnd = cast(size_t) childNode.firstToken + childNode.tokenCount;
		if (childNode.startByte < frame.byteCursor || childByteEnd > frame.byteEnd) return false;
		if (childNode.firstToken < frame.tokenCursor || childTokEnd > frame.tokenEnd) return false;
		frame.byteCursor = childByteEnd;
		frame.tokenCursor = childTokEnd;
		if (childrenOf(store, child).length > 0) {
			if (depth >= maxCstDepth) return false;
			stack[depth++] = CheckFrame(child, 0, childNode.startByte, childByteEnd, childNode.firstToken, childTokEnd);
		}
	}
	return true;
}

private bool validateLegacyTree(ref const ecrs.context.Context store, ecrs.registry.EntityId root, SyntaxNode rootNode) @trusted {
	struct CheckFrame {
		ecrs.registry.EntityId entity;
		size_t nextChild;
		size_t cursor;
		size_t expectedEnd;
	}
	CheckFrame[maxCstDepth] stack;
	size_t depth = 1;
	stack[0] = CheckFrame(root, 0, rootNode.startByte, rootNode.startByte + rootNode.byteLength);
	while (depth > 0) {
		auto frame = &stack[depth - 1];
		const kids = childrenOf(store, frame.entity);
		if (frame.nextChild >= kids.length) {
			if (kids.length > 0 && frame.cursor != frame.expectedEnd) return false;
			--depth;
			continue;
		}
		immutable child = kids[frame.nextChild++];
		const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
		if (childNode is null || childNode.startByte != frame.cursor) return false;
		frame.cursor += childNode.byteLength;
		if (childrenOf(store, child).length > 0) {
			if (depth >= maxCstDepth) return false;
			stack[depth++] = CheckFrame(child, 0, childNode.startByte, childNode.startByte + childNode.byteLength);
		}
	}
	return true;
}

private bool delimitersBalanced(const(char)[] slice, parse.grammar.DelimiterKind kind) {
	char openChar = '{';
	char closeChar = '}';
	if (kind == parse.grammar.DelimiterKind.parens) {
		openChar = '(';
		closeChar = ')';
	} else if (kind == parse.grammar.DelimiterKind.brackets) {
		openChar = '[';
		closeChar = ']';
	}
	if (slice.length < 2 || slice[0] != openChar || slice[$ - 1] != closeChar) return false;

	size_t depth = 0;
	size_t index = 0;
	while (index < slice.length) {
		immutable byteValue = slice[index];
		if (byteValue == '"' || byteValue == '\'') {
			index = skipQuoted(slice, index, byteValue);
			if (index == fp.pointer.notFound) return false;
			continue;
		}
		if (byteValue == '/' && index + 1 < slice.length && slice[index + 1] == '/') {
			index = skipLineComment(slice, index + 2);
			continue;
		}
		if (byteValue == '/' && index + 1 < slice.length && slice[index + 1] == '*') {
			index = skipBlockComment(slice, index + 2);
			if (index == fp.pointer.notFound) return false;
			continue;
		}
		if (byteValue == openChar) ++depth;
		else if (byteValue == closeChar) {
			if (depth == 0) return false;
			--depth;
			if (depth == 0 && index + 1 != slice.length) return false;
		}
		++index;
	}
	return depth == 0;
}

private size_t measureLineColumn(const(char)[] source, size_t lineStart, size_t offset, parse.grammar.IndentPolicy policy) {
	immutable tabW = policy.tabWidth == 0 ? 4 : cast(size_t) policy.tabWidth;
	size_t col = 0;
	foreach (i; lineStart .. offset) {
		immutable character = source[i];
		if (character == '\t') {
			if (policy.tabs == parse.grammar.TabPolicy.reject) return fp.pointer.notFound;
			col = policy.tabs == parse.grammar.TabPolicy.spaces ? col + 1 : ((col / tabW) + 1) * tabW;
		} else if ((cast(ubyte) character & 0xC0) != 0x80) {
			++col;
		}
	}
	return col;
}

private bool indentBalanced(const(char)[] source, size_t startByte, size_t endByte, parse.grammar.IndentPolicy policy, bool requireStrictDeeper) {
	if (startByte >= endByte || endByte > source.length) return false;
	size_t anchorLineStart = startByte;
	while (anchorLineStart > 0 && source[anchorLineStart - 1] != '\n') --anchorLineStart;
	immutable anchorCol = measureLineColumn(source, anchorLineStart, startByte, policy);
	if (anchorCol == fp.pointer.notFound) return false;

	size_t cursor = startByte;
	while (cursor < endByte) {
		while (cursor < endByte && source[cursor] != '\n') ++cursor;
		if (cursor >= endByte) break;
		++cursor;
		immutable lineStart = cursor;
		while (cursor < endByte && (source[cursor] == ' ' || source[cursor] == '\t')) ++cursor;
		if (cursor >= endByte || source[cursor] == '\n' || source[cursor] == '\r') continue;
		immutable lineCol = measureLineColumn(source, lineStart, cursor, policy);
		if (lineCol == fp.pointer.notFound) return false;
		if (requireStrictDeeper ? lineCol <= anchorCol : lineCol < anchorCol) return false;
	}
	return true;
}

private size_t skipQuoted(const(char)[] slice, size_t start, char quote) {
	if (quote == '"' && start + 3 <= slice.length && slice[start + 1] == '"' && slice[start + 2] == '"') {
		size_t quotes = 3;
		while (start + quotes < slice.length && slice[start + quotes] == '"') ++quotes;
		size_t cursor = start + quotes;
		while (cursor < slice.length) {
			if (slice[cursor] != '"') {
				++cursor;
				continue;
			}
			size_t run = 1;
			while (cursor + run < slice.length && slice[cursor + run] == '"') ++run;
			if (run == quotes) return cursor + run;
			cursor += run;
		}
		return fp.pointer.notFound;
	}
	size_t index = start + 1;
	while (index < slice.length) {
		if (slice[index] == '\\') {
			index += 2;
			continue;
		}
		if (slice[index] == quote) return index + 1;
		++index;
	}
	return fp.pointer.notFound;
}

private size_t skipLineComment(const(char)[] slice, size_t start) {
	size_t index = start;
	while (index < slice.length && slice[index] != '\n' && slice[index] != '\r')
		++index;
	return index;
}

private size_t skipBlockComment(const(char)[] slice, size_t start) {
	size_t index = start;
	while (index + 1 < slice.length) {
		if (slice[index] == '*' && slice[index + 1] == '/') return index + 2;
		++index;
	}
	return fp.pointer.notFound;
}


// --- tests -------------------------------------------------------------------

version(unittest) static import fp.testing;

@system unittest {
	// Materialized compact ECRS CST stores structural entities + flat DocumentTokens, satisfies fp.tree invariants, and preserves sibling entity ids on incremental subtree replacement.
	auto tree = createSyntaxTree();
	scope(exit) free(tree);
	static immutable string initial = "a : i32 = { 1 }\nb : i32 = { 2 }\n";
	immutable ParseEvent[10] events = [
		ParseEvent(0, initial.length, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
		ParseEvent(0, 10, 5, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(10, 15, 1, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(10, 15, 6, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(10, 15, 1, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
		ParseEvent(15, 16, parse.grammar.invalidRule, 3, EventKind.leafTrivia, 0),
		ParseEvent(16, 26, 5, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(26, 31, 1, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(26, 31, 6, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(26, 31, 1, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
	];
	fp.dynarray.DynamicArray!ParseEvent stream;
	scope(exit) fp.dynarray.free(stream);
	foreach (event; events)
		assert(fp.dynarray.pushBack(stream, event), "event pushes");
	assert(fp.dynarray.pushBack(stream, ParseEvent(31, 32, parse.grammar.invalidRule, 3, EventKind.leafTrivia, 0)), "trailing trivia pushes");
	assert(fp.dynarray.pushBack(stream, ParseEvent(0, initial.length, 0, parse.grammar.invalidToken, EventKind.closeNode, 0)), "root close pushes");

	tree.root = materializeEvents(tree.store, fp.dynarray.slice(stream), 0);
	assert(tree.root != ecrs.registry.invalidEntity, "CST materializes into ECRS");
	assert(setDocumentSource(tree.store, tree.root, initial), "DocumentSource attaches");
	assert(validateInvariants(tree.store, tree.root), "ECRS CST invariants hold");
	assert(nodeCount(tree.store, tree.root) == 3, "compact mode creates only 3 structural entities (root + 2 blocks)");
	assert(documentTokensOf(tree.store, tree.root).length == 6, "DocumentTokens holds all 6 leaf tokens and trivia");
	assert(tokenAtOffset(tree.store, tree.root, 27) == 4, "tokenAtOffset locates second block leaf token");
	assert(findDirectTokenByRule(tree.store, tree.root, tree.root, 5, 1) == 3, "findDirectTokenByRule skips tokens nested in child blocks");

	auto printed = printLossless(tree.store, tree.root);
	assert(!printed.isNull, "lossless print allocates");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, initial), "lossless print reproduces exact bytes");

	immutable secondBlock = childrenOf(tree.store, tree.root)[1];
	assert(textOf(tree.store, tree.root, secondBlock) == "{ 2 }", "second block slice matches");

	// Replace only the first block `{ 1 }` with two tokens `{ 100 }` (`tokenDelta == +1`); secondBlock keeps its exact EntityId!
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	immutable rootRule = parse.grammar.addRule(grammar, "root");
	immutable blockRule = parse.grammar.addRule(grammar, "block");
	parse.grammar.setRuleBody(grammar, rootRule, parse.grammar.exprEmpty(grammar));
	parse.grammar.setRuleBody(grammar, blockRule, parse.grammar.exprEmpty(grammar));
	parse.grammar.setRuleDelimiter(grammar, blockRule, parse.grammar.DelimiterKind.braces);
	parse.grammar.setStartRule(grammar, rootRule);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);

	immutable edit = SourceEdit(12, 13, "100");
	auto updated = applySourceEdit(initial, edit);
	assert(!updated.isNull, "source edit applies");
	scope(exit) fp.string.free(updated.get);
	immutable anchor = findReparseAnchor(tree.store, tree.root, compiled, edit, fp.string.slice(updated.get));
	assert(!anchor.isFullReparse, "balanced brace edit anchors to inner block");
	assert(anchor.ruleId == blockRule, "anchor targets block rule");

	immutable ParseEvent[4] newBlockEvents = [
		ParseEvent(0, 7, blockRule, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(0, 2, 6, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(2, 7, 6, parse.grammar.invalidToken, EventKind.leafToken, 0),
		ParseEvent(0, 7, blockRule, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
	];
	immutable newBlock = materializeEvents(tree.store, newBlockEvents[], anchor.startByte);
	assert(replaceSubtreeInStore(tree.store, tree.root, anchor, newBlock, fp.string.slice(updated.get)), "subtree replaces cleanly");
	assert(childrenOf(tree.store, tree.root)[1] == secondBlock, "untouched sibling retains its exact EntityId");
	assert(textOf(tree.store, tree.root, secondBlock) == "{ 2 }", "untouched sibling offset shifted cleanly");
	assert(documentTokensOf(tree.store, tree.root).length == 7, "DocumentTokens spliced cleanly with +1 token");
	assert(validateInvariants(tree.store, tree.root), "invariants hold after incremental replacement");
}

@system unittest {
	// Expanded mode materializes leaf entities alongside DocumentTokens, and allocation refusal cleans up without leaking in both modes.
	immutable ParseEvent[4] events = [
		ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
		ParseEvent(0, 2, 1, parse.grammar.invalidToken, EventKind.entityToken, 0),
		ParseEvent(2, 4, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
		ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
	];
	{
		auto compactStore = ecrs.context.create();
		scope(exit) ecrs.context.free(compactStore);
		immutable compactRoot = materializeEvents(compactStore, events[], 0, CstStorageMode.compact);
		assert(nodeCount(compactStore, compactRoot) == 2, "compact mode materializes root + entityToken");
		assert(validateInvariants(compactStore, compactRoot), "compact mode with entityToken satisfies invariants");

		auto expandedStore = ecrs.context.create();
		scope(exit) ecrs.context.free(expandedStore);
		immutable expandedRoot = materializeEvents(expandedStore, events[], 0, CstStorageMode.expanded);
		assert(nodeCount(expandedStore, expandedRoot) == 3, "expanded mode materializes root + all leaves");
		assert(validateInvariants(expandedStore, expandedRoot), "expanded mode satisfies invariants");
	}
	foreach (mode; [CstStorageMode.compact, CstStorageMode.expanded]) {
		for (size_t budget = 0; budget < 40; ++budget) {
			auto store = ecrs.context.create();
			scope(exit) ecrs.context.free(store);
			immutable previous = fp.testing.limitAllocations(budget);
			immutable root = materializeEvents(store, events[], 0, mode);
			fp.testing.restoreAllocator(previous);
			if (root != ecrs.registry.invalidEntity) {
				assert(validateInvariants(store, root), "succeeded materialization is valid");
				break;
			}
		}
	}
}
