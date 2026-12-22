/// Transport-free LSP query layer and `libdiagnose` integration over ECRS-backed CSTs: diagnostics with quick-fixes, semantic tokens, folding ranges, document symbols, and node-at-offset queries.
module parse.editor;

static import diagnose.diagnostics;
static import diagnose.render;
static import diagnose.source_location;
static import ecrs.context;
static import ecrs.registry;
static import ecrs.relation;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import parse.cst;
static import parse.grammar;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Category of a folding range reported for editor collapse controls.
enum FoldingKind : ubyte {
	region, /// Explicit foldable syntax region.
	comment, /// Multi-line block or line comment.
	block, /// Multi-line delimited block (`{}`, `()`, `[]`).
}

/// Category of a document symbol reported for outline views and go-to-symbol.
enum SymbolKind : ubyte {
	declaration, /// Named declaration or binding.
	function_, /// Function declaration.
	block, /// Named block or scope.
	item, /// General top-level item.
}

/// Transport-free semantic highlighting token anchored in UTF-8 bytes and 1-based line/column coordinates.
struct SemanticToken {
	size_t startByte = 0; /// Inclusive start byte offset in the document.
	size_t byteLength = 0; /// Byte length of the highlighted token.
	size_t line = 1; /// 1-based starting line number.
	size_t column = 1; /// 1-based starting byte column.
	parse.grammar.SemanticKind kind = parse.grammar.SemanticKind.none; /// Semantic token classification.
	uint modifiers = 0; /// Bitmask of language-defined modifiers.
}

/// Transport-free collapsible source region with 1-based line bounds and byte offsets.
struct FoldingRange {
	size_t startLine = 1; /// 1-based first line of the foldable range.
	size_t endLine = 1; /// 1-based last line of the foldable range (strictly greater than `startLine`).
	size_t startByte = 0; /// Inclusive start byte offset.
	size_t endByte = 0; /// Exclusive end byte offset.
	FoldingKind kind = FoldingKind.block; /// Folding category.
}

/// Transport-free outline symbol extracted from an ECRS CST.
/// Mixes in `ecrs.relation.Relates!"entity"` so entity compaction and renumbering keep `entity` valid automatically.
struct DocumentSymbol {
	mixin ecrs.relation.Relates!"entity"; /// Backing CST entity in the ECRS store.
	fp.string.String name; /// Owned display name sliced from the symbol's identifier child.
	size_t spanStart = 0; /// Inclusive byte offset of the entire declaration.
	size_t spanEnd = 0; /// Exclusive byte offset of the entire declaration.
	size_t selectionStart = 0; /// Inclusive byte offset of the symbol's name.
	size_t selectionEnd = 0; /// Exclusive byte offset of the symbol's name.
	size_t parentIndex = fp.pointer.notFound; /// Index of the enclosing symbol in the returned array, or `notFound`.
	SymbolKind kind = SymbolKind.declaration; /// Symbol category.
}

/// Result of querying the deepest CST node at a byte offset.
struct NodeQueryResult {
	ecrs.registry.EntityId entity = ecrs.registry.invalidEntity; /// Matched CST entity, or `invalidEntity`.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Rule id of the matched entity, if any.
	parse.cst.ByteSpan span; /// Half-open byte span of the matched entity.
	parse.cst.NodeKind kind = parse.cst.NodeKind.rule; /// Node kind.
}


// --- libdiagnose integration -------------------------------------------------

/// Populates `manager` with the document's `DocumentSource` and every ECRS `DiagnosticInfo` entity attached to `root`, translating attached `QuickFix` edits into `diagnose.diagnostics.Diagnostic.Fix` entries.
///
/// Params:
///   manager = Target `libdiagnose` manager.
///   filename = Display file name registered in `manager`.
///   store = ECRS store holding the parsed CST and diagnostics.
///   root = Document root entity inside `store`.
///
/// Returns: True on success, or false on allocation refusal.
///
/// Examples:
/// ---
/// static import diagnose.diagnostics;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "bad");
/// scope(exit) parse.vm.free(parsed);
/// diagnose.diagnostics.Manager manager;
/// scope(exit) diagnose.diagnostics.free(manager);
/// assert(populateDiagnoseManager(manager, "test.doir", parsed.tree.store, parsed.tree.root));
/// assert(diagnose.diagnostics.hasErrors(manager));
/// ---
bool populateDiagnoseManager(ref diagnose.diagnostics.Manager manager, const(char)[] filename, ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	if (root == ecrs.registry.invalidEntity) return true;
	const source = parse.cst.sourceOf(store, root);
	if (!diagnose.diagnostics.addSource(manager, filename, source)) return false;

	const diagEntities = parse.cst.diagnosticsOf(store, root);
	foreach (entity; diagEntities) {
		const info = ecrs.context.findComponent!(parse.cst.DiagnosticInfo)(store, entity);
		if (info is null) continue;
		if (!pushConvertedDiagnostic(manager, filename, *info)) return false;
	}
	return true;
}

/// Renders every ECRS diagnostic attached to `root` through `diagnose.render.render`, returning the formatted UTF-8 text or null on allocation refusal.
///
/// Params:
///   filename = Display file name shown in diagnostic headers.
///   store = ECRS store holding the parsed CST and diagnostics.
///   root = Document root entity inside `store`.
///   config = Formatting options controlling ANSI colors, character set, and tab width.
///
/// Returns: Owned rendered `fp.string.String`, or null on refusal.
///
/// Examples:
/// ---
/// static import diagnose.render;
/// static import fp.string;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "bad");
/// scope(exit) parse.vm.free(parsed);
/// auto rendered = renderDiagnostics("sample.doir", parsed.tree.store, parsed.tree.root, diagnose.render.RenderConfig(4, diagnose.render.ColorMode.plain, diagnose.render.CharSet.ascii));
/// assert(!rendered.isNull);
/// scope(exit) fp.string.free(rendered.get);
/// assert(fp.string.contains(rendered.get, "sample.doir", 0));
/// ---
std.typecons.Nullable!(fp.string.String) renderDiagnostics(const(char)[] filename, ref const ecrs.context.Context store, ecrs.registry.EntityId root, diagnose.render.RenderConfig config = diagnose.render.RenderConfig.init) @trusted {
	diagnose.diagnostics.Manager manager;
	scope(exit) diagnose.diagnostics.free(manager);
	if (!populateDiagnoseManager(manager, filename, store, root)) return typeof(return).init;
	return diagnose.render.render(manager, config);
}


// --- transport-free LSP queries ----------------------------------------------

/// Collects ordered semantic tokens from the ECRS CST rooted at `root` based on rule `SemanticKind`, backtick keywords, and comment trivia.
/// Release the returned array with `fp.dynarray.free`.
///
/// Params:
///   grammar = Compiled grammar supplying `SemanticKind` metadata.
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: Newly allocated `DynamicArray!SemanticToken`.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- ident !.\n@token\n@semantic(identifier)\nident <- [a-z]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "alpha");
/// scope(exit) parse.vm.free(parsed);
/// auto tokens = collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
/// scope(exit) fp.dynarray.free(tokens);
/// assert(fp.dynarray.size(tokens) == 1);
/// assert(tokens[0].kind == parse.grammar.SemanticKind.identifier);
/// ---
fp.dynarray.DynamicArray!SemanticToken collectSemanticTokens(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	fp.dynarray.DynamicArray!SemanticToken tokens;
	if (root == ecrs.registry.invalidEntity) return tokens;
	const source = parse.cst.sourceOf(store, root);
	fp.dynarray.DynamicArray!size_t lineStarts;
	scope(exit) fp.dynarray.free(lineStarts);
	if (!buildLineStarts(source, lineStarts)) return tokens;

	const docTokens = parse.cst.documentTokensOf(store, root);
	if (docTokens.length > 0 && !hasStructuralSemanticRule(grammar)) {
		if (!collectSemanticFromFlatTokens(grammar, source, lineStarts, docTokens, tokens)) {
			fp.dynarray.free(tokens);
			return tokens;
		}
		return tokens;
	}
	if (!collectSemanticFromTree(grammar, store, source, lineStarts, docTokens, root, tokens)) {
		fp.dynarray.free(tokens);
		return tokens;
	}
	return tokens;
}

/// Collects multi-line folding ranges for delimited blocks, `RuleRole.foldable` rules, and multi-line comments.
/// Release the returned array with `fp.dynarray.free`.
///
/// Params:
///   grammar = Compiled grammar supplying delimiter and role metadata.
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: Newly allocated `DynamicArray!FoldingRange`.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "@braces\nblock <- '{' [a-z\\n ]* '}' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "{\n  a\n}");
/// scope(exit) parse.vm.free(parsed);
/// auto ranges = collectFoldingRanges(compiled, parsed.tree.store, parsed.tree.root);
/// scope(exit) fp.dynarray.free(ranges);
/// assert(fp.dynarray.size(ranges) == 1);
/// assert(ranges[0].startLine == 1);
/// assert(ranges[0].endLine == 3);
/// ---
fp.dynarray.DynamicArray!FoldingRange collectFoldingRanges(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	fp.dynarray.DynamicArray!FoldingRange ranges;
	if (root == ecrs.registry.invalidEntity) return ranges;
	const source = parse.cst.sourceOf(store, root);
	fp.dynarray.DynamicArray!size_t lineStarts;
	scope(exit) fp.dynarray.free(lineStarts);
	if (!buildLineStarts(source, lineStarts)) return ranges;

	const docTokens = parse.cst.documentTokensOf(store, root);
	if (!collectFoldsRecursive(grammar, store, source, lineStarts, docTokens, root, ranges, 0)) {
		fp.dynarray.free(ranges);
		return ranges;
	}
	return ranges;
}

/// Collects hierarchical document symbols from `RuleRole.symbol` and `TopLevelPolicy.topLevelItem` nodes in the ECRS CST.
/// Release the returned array with `fp.dynarray.free`.
///
/// Params:
///   grammar = Compiled grammar supplying symbol and semantic metadata.
///   store = ECRS store holding the CST.
///   root = Document root entity.
///
/// Returns: Newly allocated `DynamicArray!DocumentSymbol`.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// static import fp.string;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- decl* !.\n@symbol\ndecl <- ident '=' num ';'\n@token\n@semantic(identifier)\nident <- [a-z]+\n@token\n@semantic(number)\nnum <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "alpha=1;beta=2;");
/// scope(exit) parse.vm.free(parsed);
/// auto symbols = collectDocumentSymbols(compiled, parsed.tree.store, parsed.tree.root);
/// scope(exit) fp.dynarray.free(symbols);
/// assert(fp.dynarray.size(symbols) == 2);
/// assert(fp.string.equal(symbols[0].name, "alpha"));
/// assert(fp.string.equal(symbols[1].name, "beta"));
/// ---
fp.dynarray.DynamicArray!DocumentSymbol collectDocumentSymbols(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	fp.dynarray.DynamicArray!DocumentSymbol symbols;
	if (root == ecrs.registry.invalidEntity) return symbols;

	struct VisitFrame {
		ecrs.registry.EntityId entity;
		size_t parentSymbol;
	}
	fp.dynarray.DynamicArray!VisitFrame worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, VisitFrame(root, fp.pointer.notFound))) return symbols;

	while (fp.dynarray.size(worklist) > 0) {
		immutable frame = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		immutable node = parse.cst.syntaxNodeOf(store, frame.entity);
		size_t currentParent = frame.parentSymbol;
		if (node.ruleId < fp.dynarray.size(grammar.rules) && node.byteLength > 0) {
			const rule = &grammar.rules[node.ruleId];
			if (rule.role == parse.grammar.RuleRole.symbol || rule.topLevel == parse.grammar.TopLevelPolicy.topLevelItem) {
				immutable foundSpan = findFirstIdentifierSpan(grammar, store, root, frame.entity, 0);
				if (!foundSpan.isNull) {
					immutable nameSpan = foundSpan.get;
					const source = parse.cst.sourceOf(store, root);
					if (nameSpan.endByte <= source.length && nameSpan.startByte < nameSpan.endByte) {
						const nameText = source[nameSpan.startByte .. nameSpan.endByte];
						immutable fullSpan = parse.cst.spanOf(store, frame.entity);
						DocumentSymbol symbol;
						std.typecons.Nullable!(fp.string.String) copied;
						copied = fp.string.clone(nameText);
						if (copied.isNull) {
							fp.dynarray.free(symbols);
							return symbols;
						}
						symbol.name = copied.get;
						symbol.spanStart = fullSpan.startByte;
						symbol.spanEnd = fullSpan.endByte;
						symbol.selectionStart = nameSpan.startByte;
						symbol.selectionEnd = nameSpan.endByte;
						symbol.entity = frame.entity;
						symbol.parentIndex = frame.parentSymbol;
						symbol.kind = SymbolKind.declaration;
						if (!fp.dynarray.pushBack(symbols, symbol)) {
							fp.dynarray.free(symbols);
							return symbols;
						}
						currentParent = fp.dynarray.size(symbols) - 1;
					}
				}
			}
		}
		const kids = parse.cst.childrenOf(store, frame.entity);
		foreach_reverse (child; kids)
			if (!fp.dynarray.pushBack(worklist, VisitFrame(child, currentParent))) {
				fp.dynarray.free(symbols);
				return symbols;
			}
	}
	return symbols;
}

/// Returns metadata for the deepest CST entity containing `byteOffset`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///   byteOffset = Target UTF-8 byte offset.
///
/// Returns: `NodeQueryResult` describing the matched CST node.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'ab' 'cd' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "abcd");
/// scope(exit) parse.vm.free(parsed);
/// immutable hit = queryNodeAtOffset(parsed.tree.store, parsed.tree.root, 3);
/// assert(hit.entity != ecrs.registry.invalidEntity);
/// assert(hit.span.startByte <= 3);
/// assert(hit.span.endByte >= 3);
/// ---
NodeQueryResult queryNodeAtOffset(ref const ecrs.context.Context store, ecrs.registry.EntityId root, size_t byteOffset) {
	immutable entity = parse.cst.nodeAtOffset(store, root, byteOffset);
	if (entity == ecrs.registry.invalidEntity) return NodeQueryResult.init;
	immutable node = parse.cst.syntaxNodeOf(store, entity);
	return NodeQueryResult(entity, node.ruleId, parse.cst.spanOf(store, entity), node.kind);
}

/// Collects the full ancestor chain from the deepest CST node at `byteOffset` up to `root`.
/// Release the returned array with `fp.dynarray.free`.
///
/// Params:
///   store = ECRS store holding the CST.
///   root = Document root entity.
///   byteOffset = Target UTF-8 byte offset.
///
/// Returns: Newly allocated `DynamicArray!NodeQueryResult`, ordered deepest-first.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item !.\nitem <- 'ok'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "ok");
/// scope(exit) parse.vm.free(parsed);
/// auto chain = collectAncestorsAtOffset(parsed.tree.store, parsed.tree.root, 1);
/// scope(exit) fp.dynarray.free(chain);
/// assert(fp.dynarray.size(chain) >= 2);
/// assert(chain[fp.dynarray.size(chain) - 1].entity == parsed.tree.root);
/// ---
fp.dynarray.DynamicArray!NodeQueryResult collectAncestorsAtOffset(ref const ecrs.context.Context store, ecrs.registry.EntityId root, size_t byteOffset) @trusted {
	fp.dynarray.DynamicArray!NodeQueryResult chain;
	ecrs.registry.EntityId current = parse.cst.nodeAtOffset(store, root, byteOffset);
	foreach (step; 0 .. parse.cst.maxCstDepth) {
		if (current == ecrs.registry.invalidEntity) break;
		immutable node = parse.cst.syntaxNodeOf(store, current);
		if (!fp.dynarray.pushBack(chain, NodeQueryResult(current, node.ruleId, parse.cst.spanOf(store, current), node.kind))) {
			fp.dynarray.free(chain);
			return chain;
		}
		if (current == root) break;
		current = parse.cst.parentOf(store, current);
	}
	return chain;
}


// --- helpers -----------------------------------------------------------------

private bool buildLineStarts(const(char)[] source, ref fp.dynarray.DynamicArray!size_t lineStarts) @trusted {
	if (!fp.dynarray.pushBack(lineStarts, 0)) return false;
	foreach (i; 0 .. source.length) {
		if (source[i] == '\n') {
			if (!fp.dynarray.pushBack(lineStarts, i + 1)) return false;
		}
	}
	return true;
}

private diagnose.source_location.LineColumn lookupLineColumn(ref const fp.dynarray.DynamicArray!size_t lineStarts, size_t byteOffset) @trusted {
	size_t low = 0;
	size_t high = fp.dynarray.size(lineStarts);
	while (low + 1 < high) {
		immutable middle = low + (high - low) / 2;
		if (lineStarts[middle] <= byteOffset) low = middle;
		else high = middle;
	}
	immutable lineStart = lineStarts[low];
	return diagnose.source_location.LineColumn(low + 1, byteOffset - lineStart + 1);
}

private diagnose.diagnostics.Kind mapSeverity(parse.cst.DiagnosticSeverity severity) {
	final switch (severity) {
		case parse.cst.DiagnosticSeverity.info:
			return diagnose.diagnostics.Kind.info;
		case parse.cst.DiagnosticSeverity.warning:
			return diagnose.diagnostics.Kind.warning;
		case parse.cst.DiagnosticSeverity.error:
			return diagnose.diagnostics.Kind.error;
	}
}

private bool pushConvertedDiagnostic(ref diagnose.diagnostics.Manager manager, const(char)[] filename, ref const parse.cst.DiagnosticInfo info) @trusted {
	diagnose.diagnostics.Diagnostic diagnostic;
	diagnostic.kind = mapSeverity(info.severity);
	diagnostic.code = fp.string.slice(info.code);
	diagnostic.location = diagnose.source_location.Location(diagnose.source_location.ByteRange(filename, info.startByte, info.endByte));

	std.typecons.Nullable!(fp.string.String) headline;
	headline = fp.string.clone(fp.string.size(info.message) > 0 ? fp.string.slice(info.message) : "syntax error");
	if (headline.isNull) return false;
	diagnostic.message = headline.get;

	std.typecons.Nullable!(fp.string.String) label;
	label = fp.string.clone(fp.string.size(info.expected) > 0 ? fp.string.slice(info.expected) : fp.string.slice(diagnostic.message));
	if (label.isNull) {
		diagnose.diagnostics.free(diagnostic);
		return false;
	}
	diagnose.diagnostics.Diagnostic.Annotation annotation;
	annotation.range = diagnose.source_location.Location(diagnose.source_location.ByteRange(filename, info.startByte, info.endByte));
	annotation.color = diagnose.diagnostics.Ansi.red;
	annotation.message = label.get;
	if (!fp.dynarray.pushBack(diagnostic.annotations, annotation)) {
		diagnose.diagnostics.free(diagnostic);
		return false;
	}

	foreach (i; 0 .. fp.dynarray.size(info.fixes)) {
		const fix = &info.fixes[i];
		foreach (j; 0 .. fp.dynarray.size(fix.edits)) {
			const edit = &fix.edits[j];
			std.typecons.Nullable!(fp.string.String) titleCopy;
			titleCopy = fp.string.clone(fix.title);
			std.typecons.Nullable!(fp.string.String) replCopy;
			replCopy = fp.string.clone(edit.replacement);
			if (titleCopy.isNull || replCopy.isNull) {
				if (!titleCopy.isNull) fp.string.free(titleCopy.get);
				if (!replCopy.isNull) fp.string.free(replCopy.get);
				diagnose.diagnostics.free(diagnostic);
				return false;
			}
			diagnose.diagnostics.Diagnostic.Fix converted;
			converted.range = diagnose.source_location.Location(diagnose.source_location.ByteRange(filename, edit.startByte, edit.endByte));
			converted.title = titleCopy.get;
			converted.replacement = replCopy.get;
			converted.preferred = fix.preferred;
			if (!fp.dynarray.pushBack(diagnostic.fixes, converted)) {
				diagnose.diagnostics.free(diagnostic);
				return false;
			}
		}
	}
	return diagnose.diagnostics.push(manager, diagnostic) !is null;
}

private bool hasStructuralSemanticRule(ref const parse.grammar.CompiledGrammar grammar) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		const rule = &grammar.rules[i];
		if (rule.semanticKind == parse.grammar.SemanticKind.none) continue;
		if (rule.role != parse.grammar.RuleRole.token && !rule.isLeafTrivia) return true;
	}
	return false;
}

private bool emitSemanticSpan(const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, size_t startByte, size_t byteLength, parse.grammar.SemanticKind kind, ref fp.dynarray.DynamicArray!SemanticToken tokens) @trusted {
	if (kind == parse.grammar.SemanticKind.none || byteLength == 0) return true;
	immutable position = lookupLineColumn(lineStarts, startByte <= source.length ? startByte : source.length);
	return fp.dynarray.pushBack(tokens, SemanticToken(startByte, byteLength, position.line, position.column, kind, 0));
}

private parse.grammar.SemanticKind leafSemanticKind(ref const parse.grammar.CompiledGrammar grammar, parse.cst.TokenEntry entry) @trusted {
	if (entry.tokenKind == parse.grammar.keywordToken) return parse.grammar.SemanticKind.keyword;
	return entry.ruleId < fp.dynarray.size(grammar.rules) ? grammar.rules[entry.ruleId].semanticKind : parse.grammar.SemanticKind.none;
}

private bool collectSemanticFromFlatTokens(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, const(parse.cst.TokenEntry)[] docTokens, ref fp.dynarray.DynamicArray!SemanticToken tokens) @trusted {
	foreach (entry; docTokens) {
		immutable kind = leafSemanticKind(grammar, entry);
		if (!emitSemanticSpan(source, lineStarts, entry.startByte, entry.byteLength, kind, tokens)) return false;
	}
	return true;
}

// A keyword leaf inside a rule that has its own kind is skipped, because the span of that rule already covers it.
private bool emitSemanticTokenRange(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, const(parse.cst.TokenEntry)[] docTokens, size_t startIndex, size_t endIndex, parse.grammar.SemanticKind enclosingKind, ref fp.dynarray.DynamicArray!SemanticToken tokens) @trusted {
	if (docTokens.length == 0 || startIndex >= endIndex || endIndex > docTokens.length) return true;
	foreach (index; startIndex .. endIndex) {
		immutable entry = docTokens[index];
		if (enclosingKind != parse.grammar.SemanticKind.none && entry.tokenKind == parse.grammar.keywordToken) continue;
		immutable kind = leafSemanticKind(grammar, entry);
		if (!emitSemanticSpan(source, lineStarts, entry.startByte, entry.byteLength, kind, tokens)) return false;
	}
	return true;
}

// bounded: depth is capped at `parse.cst.maxCstDepth`
private bool collectSemanticFromTree(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, const(parse.cst.TokenEntry)[] docTokens, ecrs.registry.EntityId entity, ref fp.dynarray.DynamicArray!SemanticToken tokens, size_t depth = 0) @trusted {
	if (depth >= parse.cst.maxCstDepth) return true;
	immutable node = parse.cst.syntaxNodeOf(store, entity);
	parse.grammar.SemanticKind kind = parse.grammar.SemanticKind.none;
	if (node.ruleId < fp.dynarray.size(grammar.rules))
		kind = grammar.rules[node.ruleId].semanticKind;
	if (kind != parse.grammar.SemanticKind.none && node.byteLength > 0) {
		if (!emitSemanticSpan(source, lineStarts, node.startByte, node.byteLength, kind, tokens)) return false;
		if (node.kind == parse.cst.NodeKind.token || node.kind == parse.cst.NodeKind.trivia || kind == parse.grammar.SemanticKind.comment || kind == parse.grammar.SemanticKind.string_ || kind == parse.grammar.SemanticKind.number || kind == parse.grammar.SemanticKind.identifier)
			return true;
	}
	size_t tokenCursor = node.firstToken;
	immutable tokenEnd = cast(size_t) node.firstToken + node.tokenCount;
	foreach (child; parse.cst.childrenOf(store, entity)) {
		immutable childNode = parse.cst.syntaxNodeOf(store, child);
		if (!emitSemanticTokenRange(grammar, source, lineStarts, docTokens, tokenCursor, childNode.firstToken, kind, tokens))
			return false;
		if (!collectSemanticFromTree(grammar, store, source, lineStarts, docTokens, child, tokens, depth + 1))
			return false;
		immutable childEnd = cast(size_t) childNode.firstToken + childNode.tokenCount;
		if (childEnd > tokenCursor) tokenCursor = childEnd;
	}
	return emitSemanticTokenRange(grammar, source, lineStarts, docTokens, tokenCursor, tokenEnd, kind, tokens);
}

private bool emitFoldIfMultiline(const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, size_t startByte, size_t endByte, FoldingKind kind, ref fp.dynarray.DynamicArray!FoldingRange ranges) @trusted {
	immutable startPos = lookupLineColumn(lineStarts, startByte <= source.length ? startByte : source.length);
	immutable endPos = lookupLineColumn(lineStarts, endByte <= source.length ? endByte : source.length);
	if (endPos.line <= startPos.line) return true;
	return fp.dynarray.pushBack(ranges, FoldingRange(startPos.line, endPos.line, startByte, endByte, kind));
}

private bool emitCommentFoldsInRange(ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, const(parse.cst.TokenEntry)[] docTokens, size_t startIndex, size_t endIndex, ref fp.dynarray.DynamicArray!FoldingRange ranges) @trusted {
	if (docTokens.length == 0 || startIndex >= endIndex || endIndex > docTokens.length) return true;
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	const rulesPtr = grammar.rules.ptr;
	foreach (index; startIndex .. endIndex) {
		immutable entry = docTokens[index];
		if (entry.ruleId >= ruleCount || entry.byteLength == 0) continue;
		if (rulesPtr[entry.ruleId].semanticKind != parse.grammar.SemanticKind.comment) continue;
		if (!emitFoldIfMultiline(source, lineStarts, entry.startByte, cast(size_t) entry.startByte + entry.byteLength, FoldingKind.comment, ranges))
			return false;
	}
	return true;
}

// bounded: depth is capped at `parse.cst.maxCstDepth`
private bool collectFoldsRecursive(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, const(char)[] source, ref const fp.dynarray.DynamicArray!size_t lineStarts, const(parse.cst.TokenEntry)[] docTokens, ecrs.registry.EntityId entity, ref fp.dynarray.DynamicArray!FoldingRange ranges, size_t depth) @trusted {
	if (depth >= parse.cst.maxCstDepth) return true;
	immutable node = parse.cst.syntaxNodeOf(store, entity);
	bool isCommentNode = false;
	if (node.ruleId < fp.dynarray.size(grammar.rules) && node.byteLength > 0) {
		const rule = &grammar.rules[node.ruleId];
		bool isFoldable = false;
		FoldingKind foldKind = FoldingKind.block;
		if (rule.delimiterKind != parse.grammar.DelimiterKind.none || rule.layoutScope != parse.grammar.LayoutScopeKind.none) {
			isFoldable = true;
			foldKind = FoldingKind.block;
		} else if (rule.role == parse.grammar.RuleRole.foldable) {
			isFoldable = true;
			foldKind = FoldingKind.region;
		} else if (rule.semanticKind == parse.grammar.SemanticKind.comment) {
			isFoldable = true;
			isCommentNode = true;
			foldKind = FoldingKind.comment;
		}
		if (isFoldable && !emitFoldIfMultiline(source, lineStarts, node.startByte, node.startByte + node.byteLength, foldKind, ranges))
			return false;
		if (isCommentNode) return true;
	}
	size_t tokenCursor = node.firstToken;
	immutable tokenEnd = cast(size_t) node.firstToken + node.tokenCount;
	foreach (child; parse.cst.childrenOf(store, entity)) {
		immutable childNode = parse.cst.syntaxNodeOf(store, child);
		if (!emitCommentFoldsInRange(grammar, source, lineStarts, docTokens, tokenCursor, childNode.firstToken, ranges))
			return false;
		if (!collectFoldsRecursive(grammar, store, source, lineStarts, docTokens, child, ranges, depth + 1))
			return false;
		immutable childEnd = cast(size_t) childNode.firstToken + childNode.tokenCount;
		if (childEnd > tokenCursor) tokenCursor = childEnd;
	}
	return emitCommentFoldsInRange(grammar, source, lineStarts, docTokens, tokenCursor, tokenEnd, ranges);
}

private std.typecons.Nullable!(parse.cst.ByteSpan) findIdentifierInTokenRange(ref const parse.grammar.CompiledGrammar grammar, const(parse.cst.TokenEntry)[] docTokens, size_t startIndex, size_t endIndex) @trusted {
	if (docTokens.length == 0 || startIndex >= endIndex || endIndex > docTokens.length) return typeof(return).init;
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	const rulesPtr = grammar.rules.ptr;
	foreach (index; startIndex .. endIndex) {
		immutable entry = docTokens[index];
		if (entry.ruleId >= ruleCount || entry.byteLength == 0) continue;
		if (rulesPtr[entry.ruleId].semanticKind == parse.grammar.SemanticKind.identifier)
			return typeof(return)(parse.cst.ByteSpan(entry.startByte, cast(size_t) entry.startByte + entry.byteLength));
	}
	return typeof(return).init;
}

// bounded: depth is capped at `parse.cst.maxCstDepth`
private std.typecons.Nullable!(parse.cst.ByteSpan) findFirstIdentifierSpan(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId entity, size_t depth) @trusted {
	if (depth >= parse.cst.maxCstDepth) return typeof(return).init;
	immutable node = parse.cst.syntaxNodeOf(store, entity);
	if (depth > 0 && node.ruleId < fp.dynarray.size(grammar.rules)) {
		const rule = &grammar.rules[node.ruleId];
		if (rule.semanticKind == parse.grammar.SemanticKind.identifier)
			return typeof(return)(parse.cst.ByteSpan(node.startByte, node.startByte + node.byteLength));
		// Do not steal an identifier from a nested symbol declaration.
		if (rule.role == parse.grammar.RuleRole.symbol || rule.topLevel == parse.grammar.TopLevelPolicy.topLevelItem)
			return typeof(return).init;
	}
	const docTokens = parse.cst.documentTokensOf(store, root);
	size_t tokenCursor = node.firstToken;
	immutable tokenEnd = cast(size_t) node.firstToken + node.tokenCount;
	foreach (child; parse.cst.childrenOf(store, entity)) {
		immutable childNode = parse.cst.syntaxNodeOf(store, child);
		immutable beforeChild = findIdentifierInTokenRange(grammar, docTokens, tokenCursor, childNode.firstToken);
		if (!beforeChild.isNull) return beforeChild;
		immutable insideChild = findFirstIdentifierSpan(grammar, store, root, child, depth + 1);
		if (!insideChild.isNull) return insideChild;
		immutable childEnd = cast(size_t) childNode.firstToken + childNode.tokenCount;
		if (childEnd > tokenCursor) tokenCursor = childEnd;
	}
	return findIdentifierInTokenRange(grammar, docTokens, tokenCursor, tokenEnd);
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import parse.fixit;
	static import parse.peg;
	static import parse.vm;
}

@system unittest {
	// Full editor query layer over a real DOIR document: semantic tokens, folding ranges, document symbols, node-at-offset, and libdiagnose rendering.
	static immutable string doirPeg = import("doir.peg");
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "doir.peg loads");

	parse.grammar.setRuleTopLevel(grammar, parse.grammar.findRule(grammar, "assignment"), parse.grammar.TopLevelPolicy.topLevelItem);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "assignment"), parse.grammar.RuleRole.symbol);
	parse.grammar.setRuleDelimiter(grammar, parse.grammar.findRule(grammar, "Block"), parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.SemanticKind.number);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.SemanticKind.comment);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.SemanticKind.comment);

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "annotated DOIR grammar compiles");

	static immutable string source = "/* file header\n   line 2 */\nmain : (v: std.u8) -> std.u8 = {\n\tinner : std.u8 = 7\n}\n";
	auto parsed = parse.vm.parseDocument(compiled, source);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "DOIR document parses cleanly");

	auto tokens = collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(tokens);
	assert(fp.dynarray.size(tokens) >= 4, "semantic tokens cover comments, identifiers, and constants");
	assert(tokens[0].kind == parse.grammar.SemanticKind.comment, "first semantic token is block comment");

	auto folds = collectFoldingRanges(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(folds);
	assert(fp.dynarray.size(folds) == 2, "folding ranges cover multi-line comment and block");
	assert(folds[0].kind == FoldingKind.comment, "first fold is multi-line comment");
	assert(folds[1].kind == FoldingKind.block, "second fold is brace block");

	auto symbols = collectDocumentSymbols(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(symbols);
	assert(fp.dynarray.size(symbols) == 2, "both outer `main` and inner `inner` symbols discovered");
	assert(fp.string.equal(symbols[0].name, "main"), "outer symbol named `main`");
	assert(fp.string.equal(symbols[1].name, "inner"), "inner symbol named `inner`");
	assert(symbols[1].parentIndex == 0, "inner symbol nests under outer symbol");

	immutable innerPos = fp.string.find(source, "inner", 0);
	auto chain = collectAncestorsAtOffset(parsed.tree.store, parsed.tree.root, innerPos + 1);
	scope(exit) fp.dynarray.free(chain);
	assert(fp.dynarray.size(chain) >= 3, "node-at-offset ancestor chain reaches from leaf up to root");
	assert(chain[fp.dynarray.size(chain) - 1].entity == parsed.tree.root, "ancestor chain terminates at document root");

	// Render a fix-it diagnostic through libdiagnose cleanly.
	parse.fixit.FixitSet set;
	scope(exit) parse.fixit.free(set);
	immutable example = parse.fixit.addExample(set, "D001", "DOIR declarations require `: Type`", "Insert `: _`", "$name:Identifier = $value:Constant", "$name : _ = $value");
	assert(parse.fixit.addSampleBinding(set, example, "name", "x"), "bind name");
	assert(parse.fixit.addSampleBinding(set, example, "value", "1"), "bind value");
	auto table = parse.fixit.compileFixits(compiled, set);
	scope(exit) parse.fixit.free(table);
	auto broken = parse.fixit.parseWithFixits(compiled, table, "x = 1");
	scope(exit) parse.vm.free(broken);
	auto rendered = renderDiagnostics("broken.doir", broken.tree.store, broken.tree.root, diagnose.render.RenderConfig(4, diagnose.render.ColorMode.plain, diagnose.render.CharSet.ascii));
	assert(!rendered.isNull, "libdiagnose renders ECRS diagnostic");
	scope(exit) fp.string.free(rendered.get);
	assert(fp.string.contains(rendered.get, "D001", 0), "rendered output includes diagnostic code");
	assert(fp.string.contains(rendered.get, "broken.doir", 0), "rendered output includes filename");
}

@system unittest { // `@keyword` implies `@semantic(keyword)` unless the rule names another kind, in either annotation order
	static immutable string pegSource =
		"@default_skip(ws)\n"
		~ "program <- plain overridden_before overridden_after silent !.\n"
		~ "@keyword\nplain <- 'if' / 'while'\n"
		~ "@semantic(type)\n@keyword\noverridden_before <- 'int'\n"
		~ "@keyword\n@semantic(operator)\noverridden_after <- 'and'\n"
		~ "@keyword\n@semantic(none)\nsilent <- 'end'\n"
		~ "@skipped\nws <- [ ]*\n";
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSource);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "keyword grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "keyword grammar compiles");
	auto parsed = parse.vm.parseDocument(compiled, "while int and end");
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "keyword sample parses");
	auto tokens = collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(tokens);
	assert(fp.dynarray.size(tokens) == 3, "`@semantic(none)` suppresses the implied keyword token");
	assert(tokens[0].kind == parse.grammar.SemanticKind.keyword, "`@keyword` alone classifies as a keyword");
	assert(tokens[0].startByte == 0, "keyword token starts at the word");
	assert(tokens[0].byteLength == "while".length, "keyword token excludes the skipped whitespace");
	assert(tokens[1].kind == parse.grammar.SemanticKind.type, "`@semantic` written before `@keyword` wins");
	assert(tokens[2].kind == parse.grammar.SemanticKind.operator_, "`@semantic` written after `@keyword` wins");
}

@system unittest { // backtick keywords are keyword tokens in flat, structural, and Pratt grammars, and never merge with a neighbouring literal or overlap an enclosing kind
	static immutable string pegSource =
		"@word(continuation)\n@default_skip(ws)\n"
		~ "program <- statement+ !.\n"
		~ "statement <- '(' `if` expression ')' / `let` identifier ';' / named\n"
		~ "@keyword\nnamed <- `end`\n"
		~ "@pratt\nexpression <- identifier\n  -- conjunction:\n  | left and <- `and`\n"
		~ "@token\nidentifier <- !<reserved> [a-z]+\n"
		~ "@token\ncontinuation <- [a-z]\n"
		~ "@skipped\nws <- [ ]*\n";
	static immutable string text = "(if a and b) let letter; end";
	static immutable string[4] expected = ["if", "and", "let", "end"];
	foreach (withStructuralKind; 0 .. 2) {
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, pegSource);
		scope(exit) parse.peg.free(loaded);
		assert(loaded.ok, "backtick grammar loads");
		// Without a structural kind, the collector reads the flat token stream instead of walking the tree.
		if (withStructuralKind == 0)
			parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "named"), parse.grammar.SemanticKind.none);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);
		assert(compiled.ok, "backtick grammar compiles");
		auto parsed = parse.vm.parseDocument(compiled, text);
		scope(exit) parse.vm.free(parsed);
		assert(parsed.ok, "backtick sample parses");
		auto tokens = collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
		scope(exit) fp.dynarray.free(tokens);
		assert(fp.dynarray.size(tokens) == expected.length, "each keyword yields exactly one token");
		foreach (i, word; expected) {
			assert(tokens[i].kind == parse.grammar.SemanticKind.keyword, "backtick keyword is classified as a keyword");
			assert(text[tokens[i].startByte .. tokens[i].startByte + tokens[i].byteLength] == word, "token covers exactly the keyword");
		}
	}
}

@system unittest { // recursive @skipped @semantic(comment) emits one semantic token and fold across nested block comments
	static import parse.peg;
	static immutable string text = "@top\ndoc <- _ ident _ !.\n@token\n@semantic(identifier)\nident <- [a-z]+\n@skipped\n_ <- ([ \\t\\r\\n] / block_comment)*\n@skipped\n@semantic(comment)\nblock_comment <- '/*' (block_comment / (!'/*' !'*/' .))* '*/'\n";
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, text);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "recursive comment PEG parses");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "recursive comment grammar compiles");
	static immutable string source = "/* outer /* inner\n   still inner */ end */\nalpha\n";
	auto parsed = parse.vm.parseDocument(compiled, source);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "nested block comment parses cleanly");
	auto tokens = collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(tokens);
	assert(fp.dynarray.size(tokens) == 2, "one comment token and one identifier token");
	assert(tokens[0].kind == parse.grammar.SemanticKind.comment, "first token is nested block comment");
	assert(tokens[0].startByte == 0, "comment token starts at byte 0");
	assert(tokens[0].byteLength == 42, "comment token spans entire nested block comment");
	assert(tokens[1].kind == parse.grammar.SemanticKind.identifier, "second token is identifier");
	auto folds = collectFoldingRanges(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(folds);
	assert(fp.dynarray.size(folds) == 1, "one multiline fold emitted");
	assert(folds[0].kind == FoldingKind.comment, "multiline nested comment folds");
}

@system unittest { // `@indent` and `@align` layout rules automatically emit FoldingKind.block folding ranges
	static import parse.peg;
	static immutable string pegText =
		"doc <- item+ !.\n" ~
		"item <- 'def' ' ' ident ':' '\\n' hws block '\\n'? / 'let' ' ' aligned '\\n'?\n" ~
		"@indent\n" ~
		"block <- stmt ('\\n' hws <same> stmt)*\n" ~
		"stmt <- ident\n" ~
		"@align\n" ~
		"aligned <- stmt ('\\n' hws <same> stmt)*\n" ~
		"@token\n" ~
		"ident <- [a-z]+\n" ~
		"@skipped\n" ~
		"hws <- [ \\t]*\n";
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegText);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "layout folding grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "layout folding grammar compiles");

	static immutable string source =
		"def foo:\n" ~
		"  one\n" ~
		"  two\n" ~
		"let alpha\n" ~
		"    beta\n";
	auto parsed = parse.vm.parseDocument(compiled, source);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "indented and aligned source parses cleanly");

	auto folds = collectFoldingRanges(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(folds);
	assert(fp.dynarray.size(folds) == 2, "both @indent block and @align block emit folding ranges");
	assert(folds[0].kind == FoldingKind.block, "@indent rule folds as FoldingKind.block");
	assert(folds[1].kind == FoldingKind.block, "@align rule folds as FoldingKind.block");
	assert(folds[0].startLine == 2, "@indent fold starts on first indented line");
	assert(folds[0].endLine == 3, "@indent fold ends on last indented line");
	assert(folds[1].startLine == 4, "@align fold starts on first aligned line");
	assert(folds[1].endLine == 5, "@align fold ends on last aligned line");
}
