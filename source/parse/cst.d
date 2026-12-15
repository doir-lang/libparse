/// ECRS-backed lossless Green/Red Concrete Syntax Tree (`SyntaxNode`, `Children`, `Parent`, `ByteOffset`, `DocumentSource`, `DiagnosticInfo`, and `QuickFixList`) plus balanced-delimiter and top-level incremental reparsing primitives.
/// Every CST node, diagnostic, and quick-fix lives as entities and components inside an `ecrs.context.Context`, directly compatible with `ecrs.tree.View`, `fp.tree` algorithms, and `ecrs.datalog`.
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
enum size_t maxCstDepth = 512;

/// Maximum number of CST entities permitted in a single document.
enum size_t maxCstNodes = 4_000_000;

/// Bitflags attached to `SyntaxNode.flags`.
enum NodeFlag : ubyte {
	none = 0, /// Clean node with no errors or special tags.
	hasError = 1 << 0, /// Node or one of its descendants is an `error` or `missing` node.
	hasTrivia = 1 << 1, /// Node or one of its descendants contains trivia.
	delimited = 1 << 2, /// Node represents a balanced delimiter container.
	recovered = 1 << 3, /// Node was produced through error recovery or an error production.
}

/// Kind of a CST node entity.
enum NodeKind : ubyte {
	rule, /// Non-terminal syntax rule node.
	token, /// Lexical leaf token node.
	trivia, /// Whitespace or comment leaf node preserved verbatim.
	error, /// Unexpected source bytes wrapped during error recovery.
	missing, /// Zero-width synthetic node marking an omitted expected token.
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

/// Position-independent Green CST payload component stored on every CST node entity.
struct SyntaxNode {
	uint byteLength = 0; /// Exact UTF-8 byte width covered by this subtree (`0` for `missing` or empty rules).
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Rule that produced this node, or `invalidRule`.
	parse.grammar.TokenKind tokenKind = parse.grammar.invalidToken; /// Explicit leaf token kind, or `invalidToken`.
	NodeKind kind = NodeKind.rule; /// Node category.
	ubyte flags = NodeFlag.none; /// Combination of `NodeFlag` bits.
}

/// Ordered child CST node entities of an internal CST node (`ecrs.relation.Relates`).
struct Children {
	mixin ecrs.relation.Relates;
}

/// Enclosing parent CST node entity of a non-root CST node (`ecrs.relation.Relates!"parent"`).
struct Parent {
	mixin ecrs.relation.Relates!"parent";
}

/// Red absolute start-byte component stored on every CST node entity (`endByte = startByte + SyntaxNode.byteLength`).
struct ByteOffset {
	size_t startByte = 0; /// Absolute byte offset in the document's `DocumentSource`.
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
}

/// One parse event recorded during bytecode execution and replayed into ECRS once committed.
struct ParseEvent {
	size_t startByte = 0; /// Inclusive start byte offset (relative to the slice being parsed).
	size_t endByte = 0; /// Exclusive end byte offset.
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

/// Self-contained parsed CST holding an owned `ecrs.context.Context` and its root entity.
/// Callers embedding `libparse` in a larger compiler may also materialize directly into their own `ecrs.context.Context`.
/// Release with `scope(exit) free(tree)`.
struct SyntaxTree {
	ecrs.context.Context store; /// ECRS store holding all CST node entities, `DocumentSource`, and diagnostics.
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

/// Releases the ECRS `Context` and every CST entity, source buffer, diagnostic, and quick-fix owned by `tree`.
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

/// Result returned by `materializeEventsCounted` pairing the created root entity with the exact count of materialized CST nodes.
package(parse) struct MaterializedRoot {
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity;
	size_t nodeCount = 0;
}

// wrapper: public API returning only the root entity from materializeEventsCounted
/// Materializes a balanced `ParseEvent` stream into ECRS entities inside `store` starting at `baseOffset`, returning the root `EntityId` or `invalidEntity` on refusal.
///
/// Params:
///   store = Target ECRS `Context`.
///   events = Balanced stream of `ParseEvent` records covering a contiguous byte range.
///   baseOffset = Absolute document byte offset added to every event's offsets.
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
/// ---
ecrs.registry.EntityId materializeEvents(ref ecrs.context.Context store, const(ParseEvent)[] events, size_t baseOffset = 0) @trusted {
	return materializeEventsCounted(store, events, baseOffset).root;
}

/// Materializes a balanced `ParseEvent` stream into ECRS entities inside `store` starting at `baseOffset`, returning both the root `EntityId` and exact materialized node count.
package(parse) MaterializedRoot materializeEventsCounted(ref ecrs.context.Context store, const(ParseEvent)[] events, size_t baseOffset = 0) @trusted {
	MaterializedRoot empty;
	if (events.length == 0) return empty;

	size_t totalNodes = 0;
	fp.dynarray.DynamicArray!uint childCounts;
	scope(exit) fp.dynarray.free(childCounts);
	if (events.length >= 64) cast(void) fp.dynarray.reserve(childCounts, events.length / 4 + 16);
	if (!prescanEvents(events, totalNodes, childCounts)) return empty;

	MaterializeIds ids;
	if (!prepareMaterializeStorages(store, ids)) return empty;

	immutable firstEntity = ecrs.context.addEntities(store, totalNodes);
	if (firstEntity == ecrs.registry.invalidEntity) return empty;

	OpenMaterializeFrame[maxCstDepth] openFrames;
	size_t stackDepth = 0;
	size_t nextEntityOffset = 0;
	size_t nextOpenIndex = 0;
	ecrs.registry.EntityId rootEntity = ecrs.registry.invalidEntity;

	foreach (event; events) {
		if (event.kind == EventKind.openNode) {
			immutable entity = cast(ecrs.registry.EntityId)(firstEntity + nextEntityOffset++);
			immutable expectedChildren = childCounts[nextOpenIndex++];
			immutable parentEnt = stackDepth > 0 ? openFrames[stackDepth - 1].entity : ecrs.registry.invalidEntity;
			SyntaxNode nodeVal = SyntaxNode(cast(uint)(event.endByte - event.startByte), event.ruleId, event.tokenKind, NodeKind.rule, event.flags);
			SyntaxNode* nodePtr = null;
			ecrs.registry.EntityId* childCursor = null;
			if (!attachMaterializedNode(store, ids, entity, nodeVal, baseOffset + event.startByte, parentEnt, expectedChildren, nodePtr, childCursor)) {
				rollbackEntities(store, firstEntity, totalNodes);
				return empty;
			}
			if (stackDepth > 0) *openFrames[stackDepth - 1].nextChildSlot++ = entity;
			else rootEntity = entity;
			openFrames[stackDepth++] = OpenMaterializeFrame(entity, nodePtr, childCursor);
		} else if (event.kind == EventKind.closeNode) {
			auto frame = openFrames[--stackDepth];
			frame.node.byteLength = cast(uint)(event.endByte - event.startByte);
			frame.node.flags |= event.flags;
			if (stackDepth > 0)
				openFrames[stackDepth - 1].node.flags |= cast(ubyte)(frame.node.flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
		} else {
			immutable entity = cast(ecrs.registry.EntityId)(firstEntity + nextEntityOffset++);
			immutable parentEnt = stackDepth > 0 ? openFrames[stackDepth - 1].entity : ecrs.registry.invalidEntity;
			immutable leafVal = makeLeafSyntaxNode(event);
			SyntaxNode* nodePtr = null;
			ecrs.registry.EntityId* childCursor = null;
			if (!attachMaterializedNode(store, ids, entity, leafVal, baseOffset + event.startByte, parentEnt, 0, nodePtr, childCursor)) {
				rollbackEntities(store, firstEntity, totalNodes);
				return empty;
			}
			if (stackDepth > 0) {
				*openFrames[stackDepth - 1].nextChildSlot++ = entity;
				openFrames[stackDepth - 1].node.flags |= cast(ubyte)(leafVal.flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
			} else {
				rootEntity = entity;
			}
		}
	}
	return MaterializedRoot(rootEntity, totalNodes);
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
///
/// Params:
///   store = Target ECRS `Context`.
///   subtreeRoot = Root entity of the subtree to delete.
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
/// assert(removeSubtree(store, root) == 2);
/// ---
size_t removeSubtree(ref ecrs.context.Context store, ecrs.registry.EntityId subtreeRoot) @trusted {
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
		if (ecrs.context.removeEntity(store, current)) ++removed;
	}
	return removed;
}

/// Recomputes `ByteOffset.startByte` for every entity in the subtree rooted at `root` in a single linear pass.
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
/// ---
bool recomputeByteOffsets(ref ecrs.context.Context store, ecrs.registry.EntityId root, size_t startOffset = 0) @trusted {
	if (root == ecrs.registry.invalidEntity) return true;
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
		if (!ecrs.context.setComponent!ByteOffset(store, frame.entity, ByteOffset(frame.offset))) return false;
		const kids = ecrs.context.findComponent!Children(store, frame.entity);
		if (kids is null || fp.dynarray.size(kids.related) == 0) continue;
		size_t childOffset = frame.offset;
		immutable count = fp.dynarray.size(kids.related);
		immutable baseLen = fp.dynarray.size(worklist);
		foreach (i; 0 .. count) {
			immutable child = kids.related[i];
			const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
			if (!fp.dynarray.pushBack(worklist, Frame(child, childOffset))) return false;
			if (childNode !is null) childOffset += childNode.byteLength;
		}
		reverseFrames(fp.dynarray.slice(worklist)[baseLen .. $]);
	}
	return true;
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
			} else if (ruleMeta.topLevel == parse.grammar.TopLevelPolicy.topLevelItem && edit.startByte > childSpan.startByte && edit.oldEndByte < childSpan.endByte) {
				best = ReparseAnchor(nextChild, current, nextIndex, childSpan.startByte, childSpan.endByte, newEnd, childNode.ruleId, false);
			}
		}
		current = nextChild;
	}
	return best;
}

/// Replaces `anchor.anchorEntity` in `store` with `newSubtree`, deleting only the old anchor's descendants, updating ancestor spans/flags, and preserving every untouched entity's `EntityId`.
///
/// Params:
///   store = Target ECRS `Context`.
///   root = Document root entity.
///   anchor = Non-full reparse anchor returned by `findReparseAnchor`.
///   newSubtree = Freshly materialized subtree root replacing `anchor.anchorEntity`.
///   updatedSource = Updated document UTF-8 source text.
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
bool replaceSubtreeInStore(ref ecrs.context.Context store, ecrs.registry.EntityId root, ReparseAnchor anchor, ecrs.registry.EntityId newSubtree, const(char)[] updatedSource) @trusted {
	assert(!anchor.isFullReparse, "replaceSubtreeInStore handles incremental non-root anchors");
	assert(anchor.parentEntity != ecrs.registry.invalidEntity, "incremental anchor has a parent");
	assert(newSubtree != ecrs.registry.invalidEntity, "replacement subtree is valid");

	auto parentKids = ecrs.context.findForWriting!Children(store, anchor.parentEntity);
	if (parentKids is null || anchor.childIndex >= fp.dynarray.size(parentKids.related)) return false;
	if (!ecrs.context.setComponent!Parent(store, newSubtree, Parent([anchor.parentEntity]))) return false;
	parentKids.related[anchor.childIndex] = newSubtree;
	immutable removedCount = removeSubtree(store, anchor.anchorEntity);

	updateAncestorsFrom(store, anchor.parentEntity);
	size_t updatedNodeCount = 0;
	const prevDoc = ecrs.context.findComponent!DocumentSource(store, root);
	if (prevDoc !is null && prevDoc.cachedNodeCount >= removedCount)
		updatedNodeCount = prevDoc.cachedNodeCount - removedCount + nodeCount(store, newSubtree);
	if (!setDocumentSource(store, root, updatedSource, updatedNodeCount)) return false;
	return shiftByteOffsetsAfter(store, root, anchor);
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
/// assert(ecrs.context.setComponent!SyntaxNode(store, node, SyntaxNode(4, 0, parse.grammar.invalidToken, NodeKind.token, 0)));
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
/// assert(ecrs.context.setComponent!SyntaxNode(store, entity, SyntaxNode(3, 0, parse.grammar.invalidToken, NodeKind.token, 0)));
/// assert(ecrs.context.setComponent!ByteOffset(store, entity, ByteOffset(5)));
/// assert(spanOf(store, entity) == ByteSpan(5, 8));
/// ---
ByteSpan spanOf(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {
	if (entity == ecrs.registry.invalidEntity) return ByteSpan.init;
	const node = ecrs.context.findComponent!SyntaxNode(store, entity);
	const offset = ecrs.context.findComponent!ByteOffset(store, entity);
	if (node is null || offset is null) return ByteSpan.init;
	return ByteSpan(offset.startByte, offset.startByte + node.byteLength);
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

/// Reconstructs the verbatim source text by walking every leaf CST entity under `root` in document order.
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
/// assert(nodeCount(store, root) == 2);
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
/// immutable ParseEvent[4] events = [
/// 	ParseEvent(0, 4, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
/// 	ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
/// 	ParseEvent(2, 4, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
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

/// Validates every CST invariant: ECRS tree integrity via `fp.tree.validateInvariants`, contiguous child spans summing to parent `byteLength`, and root width matching `DocumentSource`.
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
	const rootOffset = ecrs.context.findComponent!ByteOffset(store, root);
	if (rootNode is null || rootOffset is null) return false;
	const doc = ecrs.context.findComponent!DocumentSource(store, root);
	if (doc !is null && rootNode.byteLength != fp.string.size(doc.text)) return false;

	struct CheckFrame {
		ecrs.registry.EntityId entity;
		size_t nextChild;
		size_t cursor;
		size_t expectedEnd;
	}
	CheckFrame[maxCstDepth] stack;
	size_t depth = 1;
	stack[0] = CheckFrame(root, 0, rootOffset.startByte, rootOffset.startByte + rootNode.byteLength);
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
		const childOffset = ecrs.context.findComponent!ByteOffset(store, child);
		if (childNode is null || childOffset is null) return false;
		if (childOffset.startByte != frame.cursor) return false;
		frame.cursor += childNode.byteLength;
		if (childrenOf(store, child).length > 0) {
			if (depth >= maxCstDepth) return false;
			stack[depth++] = CheckFrame(child, 0, childOffset.startByte, childOffset.startByte + childNode.byteLength);
		}
	}
	return true;
}


// --- helpers -----------------------------------------------------------------

private struct MaterializeIds {
	ecrs.registry.ComponentId syntaxId = fp.pointer.notFound;
	ecrs.registry.ComponentId offsetId = fp.pointer.notFound;
	ecrs.registry.ComponentId parentId = fp.pointer.notFound;
	ecrs.registry.ComponentId childrenId = fp.pointer.notFound;
}

private struct OpenMaterializeFrame {
	ecrs.registry.EntityId entity = ecrs.registry.invalidEntity;
	SyntaxNode* node = null;
	ecrs.registry.EntityId* nextChildSlot = null;
}

private bool prescanEvents(const(ParseEvent)[] events, ref size_t totalNodes, ref fp.dynarray.DynamicArray!uint childCounts) @trusted {
	size_t[maxCstDepth] openStack;
	size_t depth = 0;
	foreach (event; events) {
		if (event.kind == EventKind.openNode) {
			if (depth >= maxCstDepth) return false;
			if (depth > 0) childCounts[openStack[depth - 1]]++;
			immutable openSlot = fp.dynarray.size(childCounts);
			if (!fp.dynarray.pushBack(childCounts, 0)) return false;
			openStack[depth++] = openSlot;
			totalNodes++;
		} else if (event.kind == EventKind.closeNode) {
			if (depth == 0) return false;
			--depth;
		} else {
			if (depth > 0) childCounts[openStack[depth - 1]]++;
			totalNodes++;
		}
		if (totalNodes > maxCstNodes) return false;
	}
	return depth == 0 && totalNodes > 0;
}

private bool prepareMaterializeStorages(ref ecrs.context.Context store, ref MaterializeIds ids) @trusted {
	ids.syntaxId = ecrs.registry.componentId!SyntaxNode();
	ids.offsetId = ecrs.registry.componentId!ByteOffset();
	ids.parentId = ecrs.registry.componentId!Parent();
	ids.childrenId = ecrs.registry.componentId!Children();
	if (ids.syntaxId == fp.pointer.notFound || ids.offsetId == fp.pointer.notFound || ids.parentId == fp.pointer.notFound || ids.childrenId == fp.pointer.notFound)
		return false;
	if (ecrs.context.getStorage(store, ids.syntaxId, SyntaxNode.sizeof) is null) return false;
	if (ecrs.context.getStorage(store, ids.offsetId, ByteOffset.sizeof) is null) return false;
	if (ecrs.context.getStorage(store, ids.parentId, Parent.sizeof) is null) return false;
	return ecrs.context.getStorage(store, ids.childrenId, Children.sizeof) !is null;
}

private SyntaxNode makeLeafSyntaxNode(ParseEvent event) {
	NodeKind kind = NodeKind.token;
	ubyte extraFlags = event.flags;
	if (event.kind == EventKind.leafTrivia) {
		kind = NodeKind.trivia;
		extraFlags |= NodeFlag.hasTrivia;
	} else if (event.kind == EventKind.leafError) {
		kind = NodeKind.error;
		extraFlags |= NodeFlag.hasError;
	} else if (event.kind == EventKind.leafMissing) {
		kind = NodeKind.missing;
		extraFlags |= NodeFlag.hasError;
	}
	return SyntaxNode(cast(uint)(event.endByte - event.startByte), event.ruleId, event.tokenKind, kind, extraFlags);
}

private bool attachMaterializedNode(ref ecrs.context.Context store, ref const MaterializeIds ids, ecrs.registry.EntityId entity, SyntaxNode nodeVal, size_t startByte, ecrs.registry.EntityId parentEnt, uint expectedChildren, ref SyntaxNode* outNode, ref ecrs.registry.EntityId* outChildCursor) @trusted {
	immutable hasParent = parentEnt != ecrs.registry.invalidEntity;
	immutable hasChildren = expectedChildren > 0;
	// Add the component with the largest ComponentId first so the entity's index list allocates once.
	ubyte firstPick = 0;
	ecrs.registry.ComponentId highestId = ids.syntaxId;
	if (ids.offsetId > highestId) {
		highestId = ids.offsetId;
		firstPick = 1;
	}
	if (hasParent && ids.parentId > highestId) {
		highestId = ids.parentId;
		firstPick = 2;
	}
	if (hasChildren && ids.childrenId > highestId) firstPick = 3;

	if (firstPick == 3) {
		auto kidsPtr = cast(Children*) ecrs.context.addComponent(store, entity, ids.childrenId, Children.sizeof);
		if (kidsPtr is null || fp.dynarray.growToSize(kidsPtr.related, expectedChildren) is null) return false;
		outChildCursor = kidsPtr.related.ptr;
	} else if (firstPick == 2) {
		auto parentPtr = cast(Parent*) ecrs.context.addComponent(store, entity, ids.parentId, Parent.sizeof);
		if (parentPtr is null) return false;
		*parentPtr = Parent([parentEnt]);
	} else if (firstPick == 1) {
		auto offsetPtr = cast(ByteOffset*) ecrs.context.addComponent(store, entity, ids.offsetId, ByteOffset.sizeof);
		if (offsetPtr is null) return false;
		*offsetPtr = ByteOffset(startByte);
	} else {
		outNode = cast(SyntaxNode*) ecrs.context.addComponent(store, entity, ids.syntaxId, SyntaxNode.sizeof);
		if (outNode is null) return false;
		*outNode = nodeVal;
	}

	if (firstPick != 0) {
		outNode = cast(SyntaxNode*) ecrs.context.addComponent(store, entity, ids.syntaxId, SyntaxNode.sizeof);
		if (outNode is null) return false;
		*outNode = nodeVal;
	}
	if (firstPick != 1) {
		auto offsetPtr = cast(ByteOffset*) ecrs.context.addComponent(store, entity, ids.offsetId, ByteOffset.sizeof);
		if (offsetPtr is null) return false;
		*offsetPtr = ByteOffset(startByte);
	}
	if (hasParent && firstPick != 2) {
		auto parentPtr = cast(Parent*) ecrs.context.addComponent(store, entity, ids.parentId, Parent.sizeof);
		if (parentPtr is null) return false;
		*parentPtr = Parent([parentEnt]);
	}
	if (hasChildren && firstPick != 3) {
		auto kidsPtr = cast(Children*) ecrs.context.addComponent(store, entity, ids.childrenId, Children.sizeof);
		if (kidsPtr is null || fp.dynarray.growToSize(kidsPtr.related, expectedChildren) is null) return false;
		outChildCursor = kidsPtr.related.ptr;
	}
	return true;
}

private void rollbackEntities(ref ecrs.context.Context store, ecrs.registry.EntityId firstEntity, size_t count) @trusted {
	foreach_reverse (offset; 0 .. count)
		cast(void) ecrs.context.removeEntity(store, cast(ecrs.registry.EntityId)(firstEntity + offset));
}

private bool shiftByteOffsetsAfter(ref ecrs.context.Context store, ecrs.registry.EntityId root, ReparseAnchor anchor) @trusted {
	immutable delta = cast(ptrdiff_t) anchor.newEndByte - cast(ptrdiff_t) anchor.oldEndByte;
	if (delta == 0) return true;

	immutable offsetId = ecrs.registry.componentId!ByteOffset();
	immutable childrenId = ecrs.registry.componentId!Children();
	if (offsetId == fp.pointer.notFound || childrenId == fp.pointer.notFound) return false;

	fp.dynarray.DynamicArray!(ecrs.registry.EntityId) worklist;
	scope(exit) fp.dynarray.free(worklist);

	ecrs.registry.EntityId currentParent = anchor.parentEntity;
	size_t currentChildIndex = anchor.childIndex;
	foreach (level; 0 .. maxCstDepth) {
		if (currentParent == ecrs.registry.invalidEntity) break;
		const kidsComp = cast(const(Children)*) ecrs.context.findComponent(store, currentParent, childrenId, Children.sizeof);
		if (kidsComp !is null) {
			const kids = fp.dynarray.slice(kidsComp.related);
			foreach (i; currentChildIndex + 1 .. kids.length) {
				if (!fp.dynarray.pushBack(worklist, kids[i])) return false;
			}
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
		auto offsetPtr = cast(ByteOffset*) ecrs.context.findForWriting(store, entity, offsetId, ByteOffset.sizeof);
		if (offsetPtr !is null)
			offsetPtr.startByte = cast(size_t)(cast(ptrdiff_t) offsetPtr.startByte + delta);
		const kidsComp = cast(const(Children)*) ecrs.context.findComponent(store, entity, childrenId, Children.sizeof);
		if (kidsComp !is null) {
			foreach (child; fp.dynarray.slice(kidsComp.related))
				if (!fp.dynarray.pushBack(worklist, child)) return false;
		}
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

private void updateAncestorsFrom(ref ecrs.context.Context store, ecrs.registry.EntityId start) @trusted {
	ecrs.registry.EntityId current = start;
	foreach (step; 0 .. maxCstDepth) {
		if (current == ecrs.registry.invalidEntity) break;
		uint totalLength = 0;
		ubyte mergedFlags = NodeFlag.none;
		const kids = childrenOf(store, current);
		foreach (child; kids) {
			const childNode = ecrs.context.findComponent!SyntaxNode(store, child);
			if (childNode is null) continue;
			totalLength += childNode.byteLength;
			mergedFlags |= cast(ubyte)(childNode.flags & (NodeFlag.hasError | NodeFlag.hasTrivia));
		}
		auto node = ecrs.context.findForWriting!SyntaxNode(store, current);
		if (node !is null) {
			node.byteLength = totalLength;
			node.flags = cast(ubyte)((node.flags & ~(NodeFlag.hasError | NodeFlag.hasTrivia)) | mergedFlags);
		}
		current = parentOf(store, current);
	}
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

private size_t skipQuoted(const(char)[] slice, size_t start, char quote) {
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
	// Materialized ECRS CST preserves verbatim source, satisfies fp.tree invariants, and preserves sibling entity ids on incremental subtree replacement.
	auto tree = createSyntaxTree();
	scope(exit) free(tree);
	static immutable string initial = "a : i32 = { 1 }\nb : i32 = { 2 }\n";
	immutable ParseEvent[10] events = [
		ParseEvent(0, initial.length, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
		ParseEvent(0, 10, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
		ParseEvent(10, 15, 1, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(10, 15, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
		ParseEvent(10, 15, 1, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
		ParseEvent(15, 16, parse.grammar.invalidRule, 3, EventKind.leafTrivia, 0),
		ParseEvent(16, 26, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
		ParseEvent(26, 31, 1, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(26, 31, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
		ParseEvent(26, 31, 1, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
	];
	// Close root event added via dynarray so we cover full span.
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

	auto printed = printLossless(tree.store, tree.root);
	assert(!printed.isNull, "lossless print allocates");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, initial), "lossless print reproduces exact bytes");

	immutable secondBlock = childrenOf(tree.store, tree.root)[4];
	assert(textOf(tree.store, tree.root, secondBlock) == "{ 2 }", "second block slice matches");

	// Replace only the first block `{ 1 }` with `{ 100 }`; secondBlock keeps its exact EntityId!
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

	immutable ParseEvent[3] newBlockEvents = [
		ParseEvent(0, 7, blockRule, parse.grammar.invalidToken, EventKind.openNode, NodeFlag.delimited),
		ParseEvent(0, 7, parse.grammar.invalidRule, 2, EventKind.leafToken, 0),
		ParseEvent(0, 7, blockRule, parse.grammar.invalidToken, EventKind.closeNode, NodeFlag.delimited),
	];
	immutable newBlock = materializeEvents(tree.store, newBlockEvents[], anchor.startByte);
	assert(replaceSubtreeInStore(tree.store, tree.root, anchor, newBlock, fp.string.slice(updated.get)), "subtree replaces cleanly");
	assert(childrenOf(tree.store, tree.root)[4] == secondBlock, "untouched sibling retains its exact EntityId");
	assert(textOf(tree.store, tree.root, secondBlock) == "{ 2 }", "untouched sibling offset shifted cleanly");
	assert(validateInvariants(tree.store, tree.root), "invariants hold after incremental replacement");
}

@system unittest {
	// Allocation refusal during materialization cleans up partial entities without leaking.
	immutable ParseEvent[3] events = [
		ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.openNode, 0),
		ParseEvent(0, 2, parse.grammar.invalidRule, 1, EventKind.leafToken, 0),
		ParseEvent(0, 2, 0, parse.grammar.invalidToken, EventKind.closeNode, 0),
	];
	for (size_t budget = 0; budget < 40; ++budget) {
		auto store = ecrs.context.create();
		scope(exit) ecrs.context.free(store);
		immutable previous = fp.testing.limitAllocations(budget);
		immutable root = materializeEvents(store, events[], 0);
		fp.testing.restoreAllocator(previous);
		if (root != ecrs.registry.invalidEntity) {
			assert(validateInvariants(store, root), "succeeded materialization is valid");
			break;
		}
	}
}
