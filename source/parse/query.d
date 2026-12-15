/// Optional demand-driven incremental query layer for `libparse`, built on `ecrs.query`.
/// Keeps `libparse`'s core modules (`parse.grammar`, `parse.cst`, `parse.vm`, `parse.editor`, etc.) completely free of query-engine dependencies while offering a ready-to-use `ParseEngine` with incremental CST invalidation, memoized LSP queries, early cutoff, and parallel multi-document batching.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item* !.\n@braces\nitem <- '{' ident '}'\n@token\n@semantic(identifier)\nident <- [a-z]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "{alpha}{beta}");
/// assert(semanticTokens(engine, doc).length == 2);
/// parse.vm.IncrementalStats stats;
/// immutable edited = applyEdit(engine, doc, parse.cst.SourceEdit(1, 6, "gamma"), stats);
/// assert(edited.ok);
/// assert(!stats.fellBackToFull);
/// assert(semanticTokens(engine, doc).length == 2);
/// ---
module parse.query;

static import ecrs.context;
static import ecrs.query;
public import ecrs.query : beginRevision, buildDependents, changedAt, compact, demandEach, demanding, evict, find, isQuery, markChanged, markReadersStale, query, read, renumber, revalidateStale, Revision, runSystem, System, upToDate, whenChangedAt;
static import ecrs.registry;
static import ecrs.relation;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.string;
static import parse.cst;
static import parse.editor;
static import parse.grammar;
static import parse.vm;


@nogc nothrow:


// --- engine and document components ------------------------------------------

/// ECRS component attached to a document entity linking it to its current CST root entity and latest parse summary.
/// Mixes in `ecrs.relation.Relates!"root"` so `compact` and `renumber` keep the CST link valid automatically.
struct DocumentRoot {
	mixin ecrs.relation.Relates!"root"; /// Current CST root entity in the shared ECRS store.
	size_t errorCount = 0; /// Number of parse diagnostics recorded on `root`.
	size_t stepsExecuted = 0; /// VM instruction steps executed by the most recent parse.
	bool ok = false; /// True when the most recent parse completed with zero errors and no allocation refusal.
}

/// Demand-driven query engine over an `ecrs.context.Context` bound to a compiled `libparse` grammar and default parse options.
/// Embeds `ecrs.query.QueryEngine` at offset 0 so both built-in LSP queries and user-defined queries accepting `ref ParseEngine` run natively via `ecrs.query.query` and `ecrs.query.demandEach`.
struct ParseEngine {
	ecrs.query.QueryEngine base; /// Underlying `libECRS` query engine at offset 0.
	alias base this;
	alias context = base.store; /// Store alias recognized by `ecrs.schedules`.
	const(parse.grammar.CompiledGrammar)* grammar = null; /// Borrowed compiled grammar; must outlive the engine.
	parse.vm.ParseOptions options; /// Parse options forwarded to `parse.vm.parseInto` and `parse.vm.parseIncremental`.
}

/// Owned snapshot of a parse diagnostic stored inside `DocumentDiagnosticsValue` for early-cutoff equality checks.
struct DiagnosticSnapshot {
	parse.cst.ByteSpan span; /// Half-open byte span in the document.
	parse.cst.DiagnosticSeverity severity = parse.cst.DiagnosticSeverity.error; /// Diagnostic severity level.
	fp.string.String message; /// Owned diagnostic message text.
	size_t fixCount = 0; /// Number of attached quick-fixes on the underlying diagnostic entity.

	/// Releases the owned diagnostic message.
	///
	/// Examples:
	/// ---
	/// static import fp.string;
	/// DiagnosticSnapshot snapshot;
	/// snapshot.message = fp.string.clone("unexpected token").get;
	/// snapshot.finalize();
	/// assert(snapshot.message.isNull);
	/// ---
	void finalize() @nogc nothrow {
		fp.string.free(message);
	}
}

/// Memoized value wrapper for `SemanticTokensQuery`.
struct SemanticTokensValue {
	fp.dynarray.DynamicArray!(parse.editor.SemanticToken) items; /// Ordered semantic tokens for the document.

	/// Releases the token array.
	///
	/// Examples:
	/// ---
	/// SemanticTokensValue value;
	/// value.finalize();
	/// assert(value.items.isNull);
	/// ---
	void finalize() @nogc nothrow {
		fp.dynarray.free(items);
	}
}

/// Memoized value wrapper for `FoldingRangesQuery`.
struct FoldingRangesValue {
	fp.dynarray.DynamicArray!(parse.editor.FoldingRange) items; /// Ordered folding ranges for the document.

	/// Releases the folding-range array.
	///
	/// Examples:
	/// ---
	/// FoldingRangesValue value;
	/// value.finalize();
	/// assert(value.items.isNull);
	/// ---
	void finalize() @nogc nothrow {
		fp.dynarray.free(items);
	}
}

/// Memoized value wrapper for `DocumentSymbolsQuery`.
/// Mixes in `ecrs.relation.RelatesEach` so entity compaction and renumbering update every `DocumentSymbol.entity` automatically.
struct DocumentSymbolsValue {
	mixin ecrs.relation.RelatesEach!(parse.editor.DocumentSymbol, "items");
}

/// Memoized value wrapper for `DocumentDiagnosticsQuery`.
struct DocumentDiagnosticsValue {
	fp.dynarray.DynamicArray!DiagnosticSnapshot items; /// Ordered diagnostic snapshots for the document.

	/// Releases the diagnostic snapshot array and each snapshot's owned message.
	///
	/// Examples:
	/// ---
	/// DocumentDiagnosticsValue value;
	/// value.finalize();
	/// assert(value.items.isNull);
	/// ---
	void finalize() @nogc nothrow {
		fp.dynarray.free(items);
	}
}


// --- engine lifecycle --------------------------------------------------------

/// Initializes `engine` in place on `store` and `grammar` (both must outlive `engine`).
///
/// Params:
///   engine = Engine storage to initialize.
///   store = Backing ECRS store shared by CST entities and query memos.
///   grammar = Compiled grammar used to parse and incrementally reparse documents.
///   options = Default VM options (storage mode, repair policy, fix-it advisor).
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// ParseEngine engine;
/// initialize(engine, store, compiled);
/// scope(exit) free(engine);
/// assert(validateInvariants(engine));
/// ---
void initialize(ref ParseEngine engine, ref ecrs.context.Context store, ref const parse.grammar.CompiledGrammar grammar, parse.vm.ParseOptions options = parse.vm.ParseOptions.init) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before initializing ParseEngine");

	engine = ParseEngine.init;
	ecrs.query.initialize(engine.base, store);
	engine.grammar = &grammar;
	engine.options = options;
	assert(validateInvariants(engine), "initialized ParseEngine satisfies invariants");
}

/// Creates a `ParseEngine` bound to `store` and `grammar` (both must outlive it).
///
/// Params:
///   store = Backing ECRS store.
///   grammar = Compiled grammar.
///   options = Default VM options.
///
/// Returns: Initialized `ParseEngine`; release with `free`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// assert(engine.revision == 1);
/// ---
ParseEngine create(ref ecrs.context.Context store, ref const parse.grammar.CompiledGrammar grammar, parse.vm.ParseOptions options = parse.vm.ParseOptions.init) @trusted {
	ParseEngine result;
	initialize(result, store, grammar, options);
	return result;
}

/// Checks structural invariants of `engine`.
///
/// Params:
///   engine = Engine to inspect.
///
/// Returns: True when the embedded `QueryEngine` is valid and a compiled grammar is bound.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// assert(validateInvariants(engine));
/// ---
bool validateInvariants(ref const ParseEngine engine) @trusted {
	return ecrs.query.validateInvariants(engine.base) && engine.grammar !is null && engine.grammar.ok;
}

// wrapper: releases the embedded `ecrs.query.QueryEngine` state owned by `ParseEngine`
/// Releases memory owned directly by `engine` (query entities and CST nodes remain in `engine.store`).
///
/// Params:
///   engine = Engine to release.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// free(engine);
/// ---
void free(ref ParseEngine engine) {
	ecrs.query.free(engine.base);
}


// --- document input commits --------------------------------------------------

/// Parses `source` into `engine.store`, attaches a `DocumentRoot` entity, and marks the document and CST entities changed in the current revision.
/// Must be called while no thread is demanding.
///
/// Params:
///   engine = Target parse engine.
///   source = Initial UTF-8 source text of the document.
///
/// Returns: Created document `EntityId`, or `ecrs.registry.invalidEntity` on allocation refusal.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import ecrs.registry;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- [a-z]+ !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "hello");
/// assert(doc != ecrs.registry.invalidEntity);
/// assert(documentRoot(engine, doc) != ecrs.registry.invalidEntity);
/// ---
ecrs.registry.EntityId addDocument(ref ParseEngine engine, const(char)[] source) @trusted {
	assert(validateInvariants(engine), "addDocument requires a valid ParseEngine");

	immutable parsed = parse.vm.parseInto(*engine.grammar, *engine.store, source, engine.grammar.startRule, engine.options);
	if (parsed.allocationFailed || parsed.root == ecrs.registry.invalidEntity) {
		engine.refused = true;
		return ecrs.registry.invalidEntity;
	}
	immutable documentEntity = ecrs.context.addEntity(*engine.store);
	if (documentEntity == ecrs.registry.invalidEntity) {
		parse.cst.clearDiagnostics(*engine.store, parsed.root);
		cast(void) parse.cst.removeSubtree(*engine.store, parsed.root);
		engine.refused = true;
		return ecrs.registry.invalidEntity;
	}
	immutable link = DocumentRoot([parsed.root], parsed.errorCount, parsed.stepsExecuted, parsed.ok);
	if (!ecrs.context.setComponent!DocumentRoot(*engine.store, documentEntity, link)) {
		parse.cst.clearDiagnostics(*engine.store, parsed.root);
		cast(void) parse.cst.removeSubtree(*engine.store, parsed.root);
		cast(void) ecrs.context.removeEntity(*engine.store, documentEntity);
		engine.refused = true;
		return ecrs.registry.invalidEntity;
	}
	if (!ecrs.query.markChanged(engine.base, documentEntity)
		|| !parse.cst.notifySubtreeChanged(*engine.store, parsed.root, parse.cst.CstChangeHooks(&notifyBeforeRemove, &notifyChanged, null, &engine))) {
		engine.refused = true;
	}
	return documentEntity;
}

/// Advances the engine revision, incrementally reparses `documentEntity` after `edit`, marks removed CST readers stale and changed/created CST entities updated (leaving untouched sibling subtrees valid), and updates `DocumentRoot`.
/// Must be called while no thread is demanding.
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///   edit = Byte-range replacement applied to the document source.
///   stats = Output incremental reparse telemetry.
///
/// Returns: `ParseIntoResult` for the updated document.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item* !.\n@braces\nitem <- '{' [a-z]+ '}'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "{one}{two}");
/// parse.vm.IncrementalStats stats;
/// immutable updated = applyEdit(engine, doc, parse.cst.SourceEdit(1, 4, "alpha"), stats);
/// assert(updated.ok);
/// assert(!stats.fellBackToFull);
/// assert(parse.cst.sourceOf(store, documentRoot(engine, doc)) == "{alpha}{two}");
/// ---
parse.vm.ParseIntoResult applyEdit(ref ParseEngine engine, ecrs.registry.EntityId documentEntity, parse.cst.SourceEdit edit, ref parse.vm.IncrementalStats stats) @trusted {
	assert(validateInvariants(engine), "applyEdit requires a valid ParseEngine");
	assert(documentEntity != ecrs.registry.invalidEntity, "applyEdit requires a valid document entity");

	parse.vm.ParseIntoResult result;
	const existing = ecrs.context.findComponent!DocumentRoot(*engine.store, documentEntity);
	if (existing is null) return result;

	ecrs.query.beginRevision(engine.base);
	ecrs.registry.EntityId root = existing.root;
	result = parse.vm.parseIncremental(*engine.grammar, *engine.store, root, edit, stats, engine.options, parse.cst.CstChangeHooks(&notifyBeforeRemove, &notifyChanged, null, &engine));
	if (result.allocationFailed) {
		engine.refused = true;
		return result;
	}
	immutable updated = DocumentRoot([root], result.errorCount, result.stepsExecuted, result.ok);
	if (!ecrs.context.setComponent!DocumentRoot(*engine.store, documentEntity, updated)
		|| !ecrs.query.markChanged(engine.base, documentEntity)) {
		engine.refused = true;
		result.allocationFailed = true;
		result.ok = false;
	}
	return result;
}

/// Replaces the text of `documentEntity` with `updatedText` by diffing the minimal changed byte range and delegating to `applyEdit`.
/// An identical text is a zero-cost no-op that leaves the revision and all memos untouched.
/// Must be called while no thread is demanding.
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///   updatedText = Complete replacement UTF-8 document text.
///   stats = Output incremental reparse telemetry.
///
/// Returns: `ParseIntoResult` for the updated document.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.cst;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item* !.\n@braces\nitem <- '{' [a-z]+ '}'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "{one}{two}");
/// parse.vm.IncrementalStats stats;
/// immutable updated = setDocumentText(engine, doc, "{first}{two}", stats);
/// assert(updated.ok);
/// assert(!stats.fellBackToFull);
/// assert(parse.cst.sourceOf(store, documentRoot(engine, doc)) == "{first}{two}");
/// ---
parse.vm.ParseIntoResult setDocumentText(ref ParseEngine engine, ecrs.registry.EntityId documentEntity, const(char)[] updatedText, ref parse.vm.IncrementalStats stats) @trusted {
	assert(validateInvariants(engine), "setDocumentText requires a valid ParseEngine");
	assert(documentEntity != ecrs.registry.invalidEntity, "setDocumentText requires a valid document entity");

	stats = parse.vm.IncrementalStats.init;
	parse.vm.ParseIntoResult result;
	const existing = ecrs.context.findComponent!DocumentRoot(*engine.store, documentEntity);
	if (existing is null) return result;

	const previous = parse.cst.sourceOf(*engine.store, existing.root);
	if (previous == updatedText) {
		stats.totalBytes = updatedText.length;
		stats.reusedNodes = parse.cst.nodeCount(*engine.store, existing.root);
		stats.fellBackToFull = false;
		result.root = existing.root;
		result.errorCount = existing.errorCount;
		result.stepsExecuted = 0;
		result.ok = existing.ok;
		return result;
	}
	const edit = minimalEdit(previous, updatedText);
	return applyEdit(engine, documentEntity, edit, stats);
}

/// Removes `documentEntity` and its entire CST and diagnostics from `engine.store`, marking all dependent query readers stale in a new revision.
/// Must be called while no thread is demanding.
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity to remove.
///
/// Returns: True if `documentEntity` existed and was removed.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import ecrs.registry;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "ok");
/// assert(removeDocument(engine, doc));
/// assert(documentRoot(engine, doc) == ecrs.registry.invalidEntity);
/// ---
bool removeDocument(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) @trusted {
	assert(validateInvariants(engine), "removeDocument requires a valid ParseEngine");
	if (documentEntity == ecrs.registry.invalidEntity) return false;
	const existing = ecrs.context.findComponent!DocumentRoot(*engine.store, documentEntity);
	if (existing is null) return false;

	immutable root = existing.root;
	ecrs.query.beginRevision(engine.base);
	ecrs.query.evict!DocumentRootQuery(engine, DocumentRootQuery.Key([documentEntity]));
	ecrs.query.evict!SemanticTokensQuery(engine, SemanticTokensQuery.Key([documentEntity]));
	ecrs.query.evict!FoldingRangesQuery(engine, FoldingRangesQuery.Key([documentEntity]));
	ecrs.query.evict!DocumentSymbolsQuery(engine, DocumentSymbolsQuery.Key([documentEntity]));
	ecrs.query.evict!DocumentDiagnosticsQuery(engine, DocumentDiagnosticsQuery.Key([documentEntity]));
	ecrs.query.markReadersStale(engine.base, documentEntity);
	if (root != ecrs.registry.invalidEntity) {
		parse.cst.clearDiagnostics(*engine.store, root);
		cast(void) parse.cst.removeSubtree(*engine.store, root, parse.cst.CstChangeHooks(&notifyBeforeRemove, &notifyChanged, null, &engine));
	}
	return ecrs.context.removeEntity(*engine.store, documentEntity);
}


// --- built-in memoized LSP queries -------------------------------------------

/// Memoized query returning the current CST root entity of a document entity.
/// Keeps its previous revision on incremental edits where the root entity id stays unchanged (early cutoff).
struct DocumentRootQuery {
	alias Key = ecrs.relation.Relation!1; /// Document entity id.
	alias Value = ecrs.relation.Relation!1; /// CST root entity id, or `invalidEntity` if removed.

	/// Resolves the CST root entity for `key`.
	///
	/// Params:
	///   engine = Active parse engine.
	///   key = Document entity relation key.
	///
	/// Returns: Single-entity relation holding the CST root entity.
	///
	/// Examples:
	/// ---
	/// static import ecrs.context;
	/// static import ecrs.registry;
	/// static import parse.grammar;
	/// static import parse.peg;
	/// parse.grammar.Grammar grammar;
	/// scope(exit) parse.grammar.free(grammar);
	/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
	/// scope(exit) parse.peg.free(loaded);
	/// auto compiled = parse.grammar.compileGrammar(grammar);
	/// scope(exit) parse.grammar.free(compiled);
	/// auto store = ecrs.context.create();
	/// scope(exit) ecrs.context.free(store);
	/// auto engine = create(store, compiled);
	/// scope(exit) free(engine);
	/// immutable doc = addDocument(engine, "ok");
	/// auto result = query!DocumentRootQuery(engine, DocumentRootQuery.Key([doc]));
	/// assert(result !is null);
	/// assert(result.related[0] != ecrs.registry.invalidEntity);
	/// ---
	static Value compute(ref ParseEngine engine, Key key) @nogc nothrow {
		if (!ecrs.query.read(engine.base, key.related[0])) return Value([ecrs.registry.invalidEntity]);
		const doc = ecrs.context.findComponent!DocumentRoot(*engine.store, key.related[0]);
		return Value([doc is null ? ecrs.registry.invalidEntity : doc.root]);
	}
}

/// Memoized query computing `parse.editor.collectSemanticTokens` for a document with early-cutoff equality.
struct SemanticTokensQuery {
	alias Key = ecrs.relation.Relation!1; /// Document entity id.
	alias Value = SemanticTokensValue; /// Owned semantic token list.

	/// Computes ordered semantic tokens for `key`.
	///
	/// Params:
	///   engine = Active parse engine.
	///   key = Document entity relation key.
	///
	/// Returns: Memoized `SemanticTokensValue`.
	///
	/// Examples:
	/// ---
	/// static import ecrs.context;
	/// static import fp.dynarray;
	/// static import parse.grammar;
	/// static import parse.peg;
	/// parse.grammar.Grammar grammar;
	/// scope(exit) parse.grammar.free(grammar);
	/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- ident !.\n@token\n@semantic(identifier)\nident <- [a-z]+\n");
	/// scope(exit) parse.peg.free(loaded);
	/// auto compiled = parse.grammar.compileGrammar(grammar);
	/// scope(exit) parse.grammar.free(compiled);
	/// auto store = ecrs.context.create();
	/// scope(exit) ecrs.context.free(store);
	/// auto engine = create(store, compiled);
	/// scope(exit) free(engine);
	/// immutable doc = addDocument(engine, "alpha");
	/// auto memo = query!SemanticTokensQuery(engine, SemanticTokensQuery.Key([doc]));
	/// assert(memo !is null);
	/// assert(fp.dynarray.size(memo.items) == 1);
	/// ---
	static Value compute(ref ParseEngine engine, Key key) @nogc nothrow {
		Value output;
		immutable root = readDocumentRoot(engine, key.related[0]);
		if (root == ecrs.registry.invalidEntity) return output;
		output.items = parse.editor.collectSemanticTokens(*engine.grammar, *engine.store, root);
		return output;
	}

	/// Compares two semantic-token lists element-by-element for early cutoff.
	///
	/// Params:
	///   first = Previous memoized tokens.
	///   second = Newly computed tokens.
	///
	/// Returns: True when both lists are identical.
	///
	/// Examples:
	/// ---
	/// SemanticTokensValue emptyA;
	/// SemanticTokensValue emptyB;
	/// assert(SemanticTokensQuery.valueEqual(emptyA, emptyB));
	/// ---
	static bool valueEqual(ref const Value first, ref const Value second) @nogc nothrow {
		const left = fp.dynarray.slice(first.items);
		const right = fp.dynarray.slice(second.items);
		if (left.length != right.length) return false;
		foreach (i; 0 .. left.length) {
			if (!fp.lifecycle.equal(left[i], right[i])) return false;
		}
		return true;
	}
}

/// Memoized query computing `parse.editor.collectFoldingRanges` for a document with early-cutoff equality.
struct FoldingRangesQuery {
	alias Key = ecrs.relation.Relation!1; /// Document entity id.
	alias Value = FoldingRangesValue; /// Owned folding range list.

	/// Computes ordered folding ranges for `key`.
	///
	/// Params:
	///   engine = Active parse engine.
	///   key = Document entity relation key.
	///
	/// Returns: Memoized `FoldingRangesValue`.
	///
	/// Examples:
	/// ---
	/// static import ecrs.context;
	/// static import fp.dynarray;
	/// static import parse.grammar;
	/// static import parse.peg;
	/// parse.grammar.Grammar grammar;
	/// scope(exit) parse.grammar.free(grammar);
	/// auto loaded = parse.peg.parsePegInto(grammar, "@braces\nblock <- '{' [a-z\\n ]* '}' !.\n");
	/// scope(exit) parse.peg.free(loaded);
	/// auto compiled = parse.grammar.compileGrammar(grammar);
	/// scope(exit) parse.grammar.free(compiled);
	/// auto store = ecrs.context.create();
	/// scope(exit) ecrs.context.free(store);
	/// auto engine = create(store, compiled);
	/// scope(exit) free(engine);
	/// immutable doc = addDocument(engine, "{\n  a\n}");
	/// auto memo = query!FoldingRangesQuery(engine, FoldingRangesQuery.Key([doc]));
	/// assert(memo !is null);
	/// assert(fp.dynarray.size(memo.items) == 1);
	/// ---
	static Value compute(ref ParseEngine engine, Key key) @nogc nothrow {
		Value output;
		immutable root = readDocumentRoot(engine, key.related[0]);
		if (root == ecrs.registry.invalidEntity) return output;
		output.items = parse.editor.collectFoldingRanges(*engine.grammar, *engine.store, root);
		return output;
	}

	/// Compares two folding-range lists element-by-element for early cutoff.
	///
	/// Params:
	///   first = Previous memoized ranges.
	///   second = Newly computed ranges.
	///
	/// Returns: True when both lists are identical.
	///
	/// Examples:
	/// ---
	/// FoldingRangesValue emptyA;
	/// FoldingRangesValue emptyB;
	/// assert(FoldingRangesQuery.valueEqual(emptyA, emptyB));
	/// ---
	static bool valueEqual(ref const Value first, ref const Value second) @nogc nothrow {
		const left = fp.dynarray.slice(first.items);
		const right = fp.dynarray.slice(second.items);
		if (left.length != right.length) return false;
		foreach (i; 0 .. left.length) {
			if (!fp.lifecycle.equal(left[i], right[i])) return false;
		}
		return true;
	}
}

/// Memoized query computing `parse.editor.collectDocumentSymbols` for a document with early-cutoff equality and automatic entity remapping.
struct DocumentSymbolsQuery {
	alias Key = ecrs.relation.Relation!1; /// Document entity id.
	alias Value = DocumentSymbolsValue; /// Owned remappable symbol list.

	/// Computes hierarchical outline symbols for `key`.
	///
	/// Params:
	///   engine = Active parse engine.
	///   key = Document entity relation key.
	///
	/// Returns: Memoized `DocumentSymbolsValue`.
	///
	/// Examples:
	/// ---
	/// static import ecrs.context;
	/// static import fp.dynarray;
	/// static import parse.grammar;
	/// static import parse.peg;
	/// parse.grammar.Grammar grammar;
	/// scope(exit) parse.grammar.free(grammar);
	/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- decl* !.\n@symbol\ndecl <- ident '=' num ';'\n@token\n@semantic(identifier)\nident <- [a-z]+\n@token\n@semantic(number)\nnum <- [0-9]+\n");
	/// scope(exit) parse.peg.free(loaded);
	/// auto compiled = parse.grammar.compileGrammar(grammar);
	/// scope(exit) parse.grammar.free(compiled);
	/// auto store = ecrs.context.create();
	/// scope(exit) ecrs.context.free(store);
	/// auto engine = create(store, compiled);
	/// scope(exit) free(engine);
	/// immutable doc = addDocument(engine, "alpha=1;");
	/// auto memo = query!DocumentSymbolsQuery(engine, DocumentSymbolsQuery.Key([doc]));
	/// assert(memo !is null);
	/// assert(fp.dynarray.size(memo.items) == 1);
	/// ---
	static Value compute(ref ParseEngine engine, Key key) @nogc nothrow {
		Value output;
		immutable root = readDocumentRoot(engine, key.related[0]);
		if (root == ecrs.registry.invalidEntity) return output;
		output.items = parse.editor.collectDocumentSymbols(*engine.grammar, *engine.store, root);
		return output;
	}

	/// Compares two symbol lists by name, spans, kind, entity, and parent index for early cutoff.
	///
	/// Params:
	///   first = Previous memoized symbols.
	///   second = Newly computed symbols.
	///
	/// Returns: True when both lists are identical.
	///
	/// Examples:
	/// ---
	/// DocumentSymbolsValue emptyA;
	/// DocumentSymbolsValue emptyB;
	/// assert(DocumentSymbolsQuery.valueEqual(emptyA, emptyB));
	/// ---
	static bool valueEqual(ref const Value first, ref const Value second) @nogc nothrow {
		const left = fp.dynarray.slice(first.items);
		const right = fp.dynarray.slice(second.items);
		if (left.length != right.length) return false;
		foreach (i; 0 .. left.length) {
			if (!symbolEqual(left[i], right[i])) return false;
		}
		return true;
	}
}

/// Memoized query snapshotting parse diagnostics attached to a document root with early-cutoff equality.
struct DocumentDiagnosticsQuery {
	alias Key = ecrs.relation.Relation!1; /// Document entity id.
	alias Value = DocumentDiagnosticsValue; /// Owned diagnostic snapshot list.

	/// Collects snapshots of every `parse.cst.DiagnosticInfo` attached to `key`'s CST root.
	///
	/// Params:
	///   engine = Active parse engine.
	///   key = Document entity relation key.
	///
	/// Returns: Memoized `DocumentDiagnosticsValue`.
	///
	/// Examples:
	/// ---
	/// static import ecrs.context;
	/// static import fp.dynarray;
	/// static import parse.grammar;
	/// static import parse.peg;
	/// parse.grammar.Grammar grammar;
	/// scope(exit) parse.grammar.free(grammar);
	/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
	/// scope(exit) parse.peg.free(loaded);
	/// auto compiled = parse.grammar.compileGrammar(grammar);
	/// scope(exit) parse.grammar.free(compiled);
	/// auto store = ecrs.context.create();
	/// scope(exit) ecrs.context.free(store);
	/// auto engine = create(store, compiled);
	/// scope(exit) free(engine);
	/// immutable doc = addDocument(engine, "bad");
	/// auto memo = query!DocumentDiagnosticsQuery(engine, DocumentDiagnosticsQuery.Key([doc]));
	/// assert(memo !is null);
	/// assert(fp.dynarray.size(memo.items) > 0);
	/// ---
	static Value compute(ref ParseEngine engine, Key key) @nogc nothrow {
		Value output;
		immutable root = readDocumentRoot(engine, key.related[0]);
		if (root == ecrs.registry.invalidEntity) return output;
		foreach (diagEntity; parse.cst.diagnosticsOf(*engine.store, root)) {
			const info = ecrs.context.findComponent!(parse.cst.DiagnosticInfo)(*engine.store, diagEntity);
			if (info is null) continue;
			auto cloned = fp.string.clone(fp.string.slice(info.message));
			if (cloned.isNull) {
				ecrs.query.fail(engine.base);
				return output;
			}
			auto snapshot = DiagnosticSnapshot(parse.cst.ByteSpan(info.startByte, info.endByte), info.severity, cloned.get, fp.dynarray.size(info.fixes));
			if (!fp.dynarray.pushBack(output.items, snapshot)) {
				ecrs.query.fail(engine.base);
				return output;
			}
		}
		return output;
	}

	/// Compares two diagnostic snapshot lists for early cutoff.
	///
	/// Params:
	///   first = Previous memoized diagnostics.
	///   second = Newly computed diagnostics.
	///
	/// Returns: True when both lists are identical.
	///
	/// Examples:
	/// ---
	/// DocumentDiagnosticsValue emptyA;
	/// DocumentDiagnosticsValue emptyB;
	/// assert(DocumentDiagnosticsQuery.valueEqual(emptyA, emptyB));
	/// ---
	static bool valueEqual(ref const Value first, ref const Value second) @nogc nothrow {
		const left = fp.dynarray.slice(first.items);
		const right = fp.dynarray.slice(second.items);
		if (left.length != right.length) return false;
		foreach (i; 0 .. left.length) {
			if (!diagnosticSnapshotEqual(left[i], right[i])) return false;
		}
		return true;
	}
}


// --- ergonomic memoized accessors --------------------------------------------

/// Returns the current memoized CST root entity for `documentEntity`, or `ecrs.registry.invalidEntity` if missing or refused.
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///
/// Returns: CST root `EntityId`, or `invalidEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import ecrs.registry;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "ok");
/// assert(documentRoot(engine, doc) != ecrs.registry.invalidEntity);
/// ---
ecrs.registry.EntityId documentRoot(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) {
	auto memo = ecrs.query.query!DocumentRootQuery(engine, DocumentRootQuery.Key([documentEntity]));
	return memo is null ? ecrs.registry.invalidEntity : memo.related[0];
}

/// Returns a borrowed slice of the memoized semantic tokens for `documentEntity` (zero copy on cache hits).
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///
/// Returns: Borrowed slice of `SemanticToken`, valid until the next revision mutating `documentEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- ident !.\n@token\n@semantic(identifier)\nident <- [a-z]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "alpha");
/// assert(semanticTokens(engine, doc).length == 1);
/// ---
const(parse.editor.SemanticToken)[] semanticTokens(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) {
	auto memo = ecrs.query.query!SemanticTokensQuery(engine, SemanticTokensQuery.Key([documentEntity]));
	return memo is null ? null : fp.dynarray.slice(memo.items);
}

/// Returns a borrowed slice of the memoized folding ranges for `documentEntity` (zero copy on cache hits).
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///
/// Returns: Borrowed slice of `FoldingRange`, valid until the next revision mutating `documentEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "@braces\nblock <- '{' [a-z\\n ]* '}' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "{\n  a\n}");
/// assert(foldingRanges(engine, doc).length == 1);
/// ---
const(parse.editor.FoldingRange)[] foldingRanges(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) {
	auto memo = ecrs.query.query!FoldingRangesQuery(engine, FoldingRangesQuery.Key([documentEntity]));
	return memo is null ? null : fp.dynarray.slice(memo.items);
}

/// Returns a borrowed slice of the memoized document symbols for `documentEntity` (zero copy on cache hits).
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///
/// Returns: Borrowed slice of `DocumentSymbol`, valid until the next revision mutating `documentEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- decl* !.\n@symbol\ndecl <- ident '=' num ';'\n@token\n@semantic(identifier)\nident <- [a-z]+\n@token\n@semantic(number)\nnum <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "alpha=1;");
/// assert(documentSymbols(engine, doc).length == 1);
/// ---
const(parse.editor.DocumentSymbol)[] documentSymbols(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) {
	auto memo = ecrs.query.query!DocumentSymbolsQuery(engine, DocumentSymbolsQuery.Key([documentEntity]));
	return memo is null ? null : fp.dynarray.slice(memo.items);
}

/// Returns a borrowed slice of the memoized diagnostic snapshots for `documentEntity` (zero copy on cache hits).
///
/// Params:
///   engine = Target parse engine.
///   documentEntity = Document entity created by `addDocument`.
///
/// Returns: Borrowed slice of `DiagnosticSnapshot`, valid until the next revision mutating `documentEntity`.
///
/// Examples:
/// ---
/// static import ecrs.context;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto store = ecrs.context.create();
/// scope(exit) ecrs.context.free(store);
/// auto engine = create(store, compiled);
/// scope(exit) free(engine);
/// immutable doc = addDocument(engine, "bad");
/// assert(documentDiagnostics(engine, doc).length > 0);
/// ---
const(DiagnosticSnapshot)[] documentDiagnostics(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) {
	auto memo = ecrs.query.query!DocumentDiagnosticsQuery(engine, DocumentDiagnosticsQuery.Key([documentEntity]));
	return memo is null ? null : fp.dynarray.slice(memo.items);
}


// --- helpers -----------------------------------------------------------------

static assert(ecrs.query.isQueryEngine!ParseEngine, "ParseEngine embeds ecrs.query.QueryEngine at offset 0");
static assert(ecrs.registry.hasRemapEntities!DocumentRoot, "DocumentRoot supports entity remapping");
static assert(ecrs.registry.hasRemapEntities!DocumentSymbolsValue, "DocumentSymbolsValue supports entity remapping");

private void notifyBeforeRemove(void* userData, ecrs.registry.EntityId entity) @nogc nothrow {
	auto engine = cast(ParseEngine*) userData;
	ecrs.query.markReadersStale(engine.base, entity);
}

private void notifyChanged(void* userData, ecrs.registry.EntityId entity) @nogc nothrow {
	auto engine = cast(ParseEngine*) userData;
	if (!ecrs.query.markChanged(engine.base, entity)) engine.refused = true;
}

private ecrs.registry.EntityId readDocumentRoot(ref ParseEngine engine, ecrs.registry.EntityId documentEntity) @nogc nothrow {
	auto rootMemo = ecrs.query.query!DocumentRootQuery(engine, DocumentRootQuery.Key([documentEntity]));
	if (rootMemo is null) return ecrs.registry.invalidEntity;
	immutable root = rootMemo.related[0];
	if (root == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;
	if (!ecrs.query.read(engine.base, root)) return ecrs.registry.invalidEntity;
	return root;
}

private parse.cst.SourceEdit minimalEdit(const(char)[] previous, const(char)[] updated) @nogc nothrow {
	size_t prefix = 0;
	immutable shorter = previous.length < updated.length ? previous.length : updated.length;
	while (prefix < shorter && previous[prefix] == updated[prefix]) ++prefix;

	size_t oldEnd = previous.length;
	size_t newEnd = updated.length;
	while (oldEnd > prefix && newEnd > prefix && previous[oldEnd - 1] == updated[newEnd - 1]) {
		--oldEnd;
		--newEnd;
	}
	return parse.cst.SourceEdit(prefix, oldEnd, updated[prefix .. newEnd]);
}

private bool symbolEqual(ref const parse.editor.DocumentSymbol first, ref const parse.editor.DocumentSymbol second) @nogc nothrow {
	return first.entity == second.entity
		&& first.spanStart == second.spanStart
		&& first.spanEnd == second.spanEnd
		&& first.selectionStart == second.selectionStart
		&& first.selectionEnd == second.selectionEnd
		&& first.parentIndex == second.parentIndex
		&& first.kind == second.kind
		&& fp.string.slice(first.name) == fp.string.slice(second.name);
}

private bool diagnosticSnapshotEqual(ref const DiagnosticSnapshot first, ref const DiagnosticSnapshot second) @nogc nothrow {
	return first.span == second.span
		&& first.severity == second.severity
		&& first.fixCount == second.fixCount
		&& fp.string.slice(first.message) == fp.string.slice(second.message);
}


// --- tests -------------------------------------------------------------------

version (unittest) {
	static import bc.threadpool;
	static import core.atomic;
	static import fp.algorithms;
	static import fp.testing;
	static import parse.peg;

	private shared size_t blockDigestRuns;
	private shared size_t foldingConsumerRuns;
	private shared size_t symbolConsumerRuns;
	private shared size_t diagnosticConsumerRuns;

	// Per-CST-block query keyed on (documentEntity, blockEntity); reads ONLY the block entity so untouched sibling blocks survive edits with 0 recomputes!
	private struct BlockKey {
		mixin ecrs.relation.Relates!("document", "block");
	}

	private struct BlockDigestQuery {
		alias Key = BlockKey;
		alias Value = ulong;

		static ulong compute(ref ParseEngine engine, BlockKey key) @nogc nothrow {
			core.atomic.atomicOp!"+="(blockDigestRuns, 1);
			if (!ecrs.query.read(engine.base, key.block)) return 0;
			const doc = ecrs.context.findComponent!DocumentRoot(*engine.store, key.document);
			if (doc is null || doc.root == ecrs.registry.invalidEntity) return 0;
			const text = parse.cst.textOf(*engine.store, doc.root, key.block);
			return fp.algorithms.hashBytes(cast(const(ubyte)[]) text);
		}
	}

	private struct FoldingCountQuery {
		alias Key = ecrs.relation.Relation!1;
		alias Value = size_t;

		static size_t compute(ref ParseEngine engine, Key key) @nogc nothrow {
			core.atomic.atomicOp!"+="(foldingConsumerRuns, 1);
			return foldingRanges(engine, key.related[0]).length;
		}
	}

	private struct SymbolCountQuery {
		alias Key = ecrs.relation.Relation!1;
		alias Value = size_t;

		static size_t compute(ref ParseEngine engine, Key key) @nogc nothrow {
			core.atomic.atomicOp!"+="(symbolConsumerRuns, 1);
			return documentSymbols(engine, key.related[0]).length;
		}
	}

	private struct DiagnosticCountQuery {
		alias Key = ecrs.relation.Relation!1;
		alias Value = size_t;

		static size_t compute(ref ParseEngine engine, Key key) @nogc nothrow {
			core.atomic.atomicOp!"+="(diagnosticConsumerRuns, 1);
			return documentDiagnostics(engine, key.related[0]).length;
		}
	}
}

@system unittest {
	// Per-subtree incremental reuse: editing block 0 leaves sibling block memos untouched even when byte offsets shift.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	enum sourceGrammar =
		"prog <- item* !.\n"
		~ "@braces\n"
		~ "item <- '{' ws ident ws '}' ws\n"
		~ "@token\n@semantic(identifier)\n"
		~ "ident <- [a-z_]+\n"
		~ "@trivia\n"
		~ "ws <- [ \\t\\n\\r]*\n";
	auto loaded = parse.peg.parsePegInto(grammar, sourceGrammar);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "test grammar parsed");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "test grammar compiled");

	auto store = ecrs.context.create();
	scope(exit) ecrs.context.free(store);
	auto engine = create(store, compiled);
	scope(exit) free(engine);

	immutable doc = addDocument(engine, "{ alpha }{ beta }{ gamma }");
	assert(doc != ecrs.registry.invalidEntity, "document added");
	immutable root = documentRoot(engine, doc);
	const initialBlocks = parse.cst.childrenOf(store, root);
	assert(initialBlocks.length == 3, "parsed three top-level blocks");
	immutable blockZero = initialBlocks[0];
	immutable blockOne = initialBlocks[1];
	immutable blockTwo = initialBlocks[2];

	core.atomic.atomicStore(blockDigestRuns, size_t(0));
	immutable digestZero = *ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, blockZero]));
	immutable digestOne = *ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, blockOne]));
	immutable digestTwo = *ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, blockTwo]));
	assert(core.atomic.atomicLoad(blockDigestRuns) == 3, "initial demand computed all three blocks");
	assert(digestZero != digestOne, "distinct blocks have distinct digests");

	// Grow block 0 from "{ alpha }" to "{ alpha_extended }" (+9 bytes), shifting block 1 and block 2 offsets.
	parse.vm.IncrementalStats stats;
	immutable edited = applyEdit(engine, doc, parse.cst.SourceEdit(2, 7, "alpha_extended"), stats);
	assert(edited.ok, "incremental edit succeeded");
	assert(!stats.fellBackToFull, "edit stayed incremental inside block 0");
	assert(documentRoot(engine, doc) == root, "incremental edit preserved root entity id");

	const updatedBlocks = parse.cst.childrenOf(store, root);
	assert(updatedBlocks.length == 3, "still three blocks after edit");
	assert(updatedBlocks[0] != blockZero, "block 0 was replaced");
	assert(updatedBlocks[1] == blockOne, "block 1 preserved its EntityId");
	assert(updatedBlocks[2] == blockTwo, "block 2 preserved its EntityId");

	// Untouched sibling blocks reuse their memos with zero recomputation despite shifted byte offsets!
	core.atomic.atomicStore(blockDigestRuns, size_t(0));
	assert(*ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, blockOne])) == digestOne, "block 1 reused memo");
	assert(*ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, blockTwo])) == digestTwo, "block 2 reused memo");
	assert(core.atomic.atomicLoad(blockDigestRuns) == 0, "untouched sibling blocks did not recompute");

	immutable digestZeroUpdated = *ecrs.query.query!BlockDigestQuery(engine, BlockKey([doc, updatedBlocks[0]]));
	assert(digestZeroUpdated != digestZero, "edited block 0 computed new digest");
	assert(core.atomic.atomicLoad(blockDigestRuns) == 1, "only new block 0 computed");
	assert(semanticTokens(engine, doc).length == 3, "semantic tokens updated cleanly");
}

@system unittest {
	// Early cutoff on folding ranges, document symbols, diagnostics, no-op setDocumentText, and compaction.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	enum sourceGrammar =
		"prog <- decl* !.\n"
		~ "@symbol\n"
		~ "decl <- 'fn' ws ident ws block ws\n"
		~ "@braces\n"
		~ "block <- '{' ws ident ws '}'\n"
		~ "@token\n@semantic(identifier)\n"
		~ "ident <- [a-z_]+\n"
		~ "@trivia\n"
		~ "ws <- [ \\t\\n\\r]*\n";
	auto loaded = parse.peg.parsePegInto(grammar, sourceGrammar);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "early-cutoff grammar parsed");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "early-cutoff grammar compiled");

	auto store = ecrs.context.create();
	scope(exit) ecrs.context.free(store);
	auto engine = create(store, compiled);
	scope(exit) free(engine);

	immutable doc = addDocument(engine, "fn alpha {\n  one\n}\nfn beta {\n  two\n}\n");
	assert(doc != ecrs.registry.invalidEntity, "document added");

	core.atomic.atomicStore(foldingConsumerRuns, size_t(0));
	core.atomic.atomicStore(symbolConsumerRuns, size_t(0));
	core.atomic.atomicStore(diagnosticConsumerRuns, size_t(0));
	assert(*ecrs.query.query!FoldingCountQuery(engine, FoldingCountQuery.Key([doc])) == 2, "two multi-line folding ranges");
	assert(*ecrs.query.query!SymbolCountQuery(engine, SymbolCountQuery.Key([doc])) == 2, "two document symbols");
	assert(*ecrs.query.query!DiagnosticCountQuery(engine, DiagnosticCountQuery.Key([doc])) == 0, "zero diagnostics initially");
	assert(core.atomic.atomicLoad(foldingConsumerRuns) == 1, "folding consumer ran once");
	assert(core.atomic.atomicLoad(symbolConsumerRuns) == 1, "symbol consumer ran once");
	assert(core.atomic.atomicLoad(diagnosticConsumerRuns) == 1, "diagnostic consumer ran once");

	// Same-length edit inside alpha's body ("one" -> "six"): folding ranges, symbols, and empty diagnostics all stay equal and cut off consumers!
	parse.vm.IncrementalStats stats;
	immutable sameLen = setDocumentText(engine, doc, "fn alpha {\n  six\n}\nfn beta {\n  two\n}\n", stats);
	assert(sameLen.ok, "same-length edit succeeded");
	assert(!stats.fellBackToFull, "setDocumentText narrowed edit to incremental anchor");
	assert(*ecrs.query.query!FoldingCountQuery(engine, FoldingCountQuery.Key([doc])) == 2, "folding count unchanged");
	assert(*ecrs.query.query!SymbolCountQuery(engine, SymbolCountQuery.Key([doc])) == 2, "symbol count unchanged");
	assert(*ecrs.query.query!DiagnosticCountQuery(engine, DiagnosticCountQuery.Key([doc])) == 0, "diagnostic count unchanged");
	assert(core.atomic.atomicLoad(foldingConsumerRuns) == 1, "FoldingCountQuery cut off early");
	assert(core.atomic.atomicLoad(symbolConsumerRuns) == 1, "SymbolCountQuery cut off early");
	assert(core.atomic.atomicLoad(diagnosticConsumerRuns) == 1, "DiagnosticCountQuery cut off early");

	// No-op setDocumentText does not even advance revision.
	immutable revBeforeNoop = engine.revision;
	immutable noopResult = setDocumentText(engine, doc, "fn alpha {\n  six\n}\nfn beta {\n  two\n}\n", stats);
	assert(noopResult.ok, "no-op setDocumentText succeeded");
	assert(engine.revision == revBeforeNoop, "no-op setDocumentText kept revision unchanged");

	// Introduce a syntax error: diagnostics update and re-run consumer; fixing it restores clean state.
	immutable broken = setDocumentText(engine, doc, "fn alpha {\n  !!!\n}\n", stats);
	assert(!broken.ok, "invalid syntax produced error");
	assert(*ecrs.query.query!DiagnosticCountQuery(engine, DiagnosticCountQuery.Key([doc])) > 0, "diagnostics consumer observed error");
	assert(core.atomic.atomicLoad(diagnosticConsumerRuns) == 2, "diagnostics consumer re-ran on error");
	immutable fixed = setDocumentText(engine, doc, "fn alpha {\n  six\n}\nfn beta {\n  two\n}\n", stats);
	assert(fixed.ok, "syntax restored");
	assert(*ecrs.query.query!DiagnosticCountQuery(engine, DiagnosticCountQuery.Key([doc])) == 0, "diagnostics cleared on fix");

	// Compaction remaps DocumentRoot, CST nodes, QueryTable keys, and DocumentSymbolsValue memos without invalidating caches.
	assert(*ecrs.query.query!SymbolCountQuery(engine, SymbolCountQuery.Key([doc])) == 2, "symbols refreshed before compact");
	static struct TrackedDoc {
		mixin ecrs.relation.Relates!"doc";
	}
	auto tracked = ecrs.context.addSingleton!TrackedDoc(store);
	assert(tracked !is null, "tracked doc singleton stored");
	tracked.doc = doc;
	immutable spare = ecrs.context.addEntity(store);
	assert(spare != ecrs.registry.invalidEntity, "spare entity added");
	assert(ecrs.context.removeEntity(store, spare), "spare entity removed");
	immutable runsBeforeCompact = core.atomic.atomicLoad(symbolConsumerRuns);
	assert(compact(engine.base), "compact succeeded over ParseEngine");
	immutable remappedDoc = ecrs.context.findSingleton!TrackedDoc(store).doc;
	assert(*ecrs.query.query!SymbolCountQuery(engine, SymbolCountQuery.Key([remappedDoc])) == 2, "symbols still cached after compact");
	assert(core.atomic.atomicLoad(symbolConsumerRuns) == runsBeforeCompact, "compaction preserved symbol memo without recomputing");
	assert(documentSymbols(engine, remappedDoc).length == 2, "documentSymbols accessor hits remapped memo");
	assert(removeDocument(engine, remappedDoc), "removeDocument succeeded");
	assert(documentRoot(engine, remappedDoc) == ecrs.registry.invalidEntity, "removed document reports invalid root");
}

@system unittest {
	// Multi-document parallel batching via demandEach and allocation-refusal resilience.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, "prog <- item* !.\n@token\n@semantic(identifier)\nitem <- [a-z]+ [ ]*\n");
	scope(exit) parse.peg.free(loaded);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);

	auto pool = bc.threadpool.create(4);
	assert(pool !is null, "thread pool created");
	scope(exit) bc.threadpool.free(pool);

	auto store = ecrs.context.create();
	scope(exit) ecrs.context.free(store);
	auto engine = create(store, compiled);
	scope(exit) free(engine);
	engine.workers = pool;

	SemanticTokensQuery.Key[12] keys;
	foreach (i, ref key; keys) {
		immutable doc = addDocument(engine, "alpha beta gamma");
		assert(doc != ecrs.registry.invalidEntity, "batch document added");
		key = SemanticTokensQuery.Key([doc]);
	}
	assert(demandEach!SemanticTokensQuery(engine, keys[]), "parallel SemanticTokensQuery batch succeeded");
	foreach (key; keys) assert(semanticTokens(engine, key.related[0]).length == 3, "each document has 3 semantic tokens");

	// Allocation refusal on addDocument leaves store clean and sets refused.
	auto previous = fp.testing.limitAllocations(0);
	immutable refusedDoc = addDocument(engine, "alpha");
	fp.testing.restoreAllocator(previous);
	assert(refusedDoc == ecrs.registry.invalidEntity, "zero-budget addDocument returned invalidEntity");
	assert(engine.refused, "refused flag set on allocation failure");
}
