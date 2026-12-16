/// Self-hosted PEG grammar loader built directly on `libparse`: parses `.peg` text into an ECRS CST using `parse.vm` and lowers the ECRS CST into a `parse.grammar.Grammar`.
/// Supports standard PEG syntax, Unicode character classes, grammar extension merging, cut (`^` / `^label`), recovery (`~label(...)`), rule annotations (`@trivia`, `@token`, `@inline`, `@symbol`, `@fold`, `@top`, `@braces`, `@parens`, `@brackets`, `@semantic(kind)`, `@action(name)`, `@pratt`, `@extend(...)`), inline Pratt precedence tiers and arms, declarative `@fixit` blocks, and trailing verbatim inline `{ ... }` action blocks.
module parse.peg;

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
static import parse.vm;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum CST lowering recursion depth while building expressions from a parsed PEG CST.
enum size_t maxPegDepth = 96;

/// Maximum input byte length accepted by `parsePegInto`.
enum size_t maxPegSourceSize = 4 * 1024 * 1024;

/// Canonical self-hosted PEG meta-grammar source (`tests/fixtures/peg.peg`), including `@symbol`, `@braces`, `@parens`, `@semantic(...)`, and `@fixit(PEG001)`.
enum string canonicalPegGrammarSource = import("peg.peg");

/// Result of parsing a PEG grammar text into a `parse.grammar.Grammar`.
/// Release `errorMessage` with `free`.
struct PegLoadResult {
	fp.string.String errorMessage; /// Owned error message when `ok` is false.
	size_t errorOffset = 0; /// Byte offset in the PEG source where an error occurred.
	size_t rulesLoaded = 0; /// Number of rule definitions loaded from this source.
	size_t fixitsLoaded = 0; /// Number of `@fixit` declarations loaded from this source.
	bool ok = false; /// True if the PEG source parsed and lowered cleanly.
}


// --- lifecycle and self-hosted loading ---------------------------------------

/// Frees owned memory inside `result`, leaving it empty.
///
/// Params:
///   result = Load result to release.
///
/// Examples:
/// ---
/// PegLoadResult result;
/// free(result);
/// assert(!result.ok);
/// ---
void free(ref PegLoadResult result) {
	fp.string.free(result.errorMessage);
	result = PegLoadResult.init;

	assert(!result.ok, "load result cleared after free");
}

/// Constructs the bootstrap PEG meta-grammar programmatically in `parse.grammar.Grammar` IR.
/// Compiling this grammar lets `libparse` parse `.peg` files (including its own `peg.peg` definition) into lossless ECRS CSTs.
///
/// Returns: Mutable PEG meta-grammar; release with `parse.grammar.free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// auto meta = buildPegMetaGrammar();
/// scope(exit) parse.grammar.free(meta);
/// auto compiled = parse.grammar.compileGrammar(meta);
/// scope(exit) parse.grammar.free(compiled);
/// assert(compiled.ok);
/// ---
parse.grammar.Grammar buildPegMetaGrammar() @trusted {
	parse.grammar.Grammar meta;
	MetaRuleIds ids = allocateMetaRuleIds(meta);
	if (ids.spacing == parse.grammar.invalidRule) {
		parse.grammar.free(meta);
		return parse.grammar.Grammar.init;
	}
	if (!defineMetaLexicalRules(meta, ids) || !defineMetaSyntaxRules(meta, ids)) {
		parse.grammar.free(meta);
		return parse.grammar.Grammar.init;
	}
	configureMetaAnnotations(meta, ids);
	parse.grammar.setStartRule(meta, ids.grammar);

	assert(parse.grammar.validateInvariants(meta), "bootstrap PEG meta-grammar satisfies invariants");
	return meta;
}

/// Parses PEG grammar text `source` into `grammar` using `libparse`'s own compiled PEG meta-grammar and ECRS CST.
/// When `grammar.startRule` is `invalidRule`, the first rule defined in `source` becomes the start rule.
///
/// Params:
///   grammar = Target grammar populated or extended in place.
///   source = UTF-8 PEG grammar text.
///
/// Returns: `PegLoadResult` reporting success, rules loaded, or error offset and message; release with `free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parsePegInto(grammar, "start <- 'a' / 'b'\n");
/// scope(exit) free(loaded);
/// assert(loaded.ok);
/// assert(loaded.rulesLoaded == 1);
/// assert(parse.grammar.findRule(grammar, "start") != parse.grammar.invalidRule);
/// ---
PegLoadResult parsePegInto(ref parse.grammar.Grammar grammar, const(char)[] source) @trusted {
	assert(parse.grammar.validateInvariants(grammar), "grammar invariants hold before parsePegInto");

	PegLoadResult result;
	auto meta = buildPegMetaGrammar();
	scope(exit) parse.grammar.free(meta);
	auto compiledMeta = parse.grammar.compileGrammar(meta);
	scope(exit) parse.grammar.free(compiledMeta);
	if (!compiledMeta.ok) {
		setLoadError(result, 0, "failed to compile bootstrap PEG meta-grammar");
		return result;
	}
	return parsePegWithMeta(grammar, compiledMeta, source);
}

/// Parses PEG grammar text `source` with a caller-supplied compiled PEG meta-grammar (either `buildPegMetaGrammar` or a self-hosted grammar loaded from `peg.peg`) and lowers the resulting ECRS CST into `grammar`.
///
/// Params:
///   grammar = Target grammar populated or extended in place.
///   metaGrammar = Compiled PEG meta-grammar defining `Grammar`, `RuleDef`, `Choice`, `Sequence`, `Prefix`, `Postfix`, and `Primary`.
///   source = UTF-8 PEG grammar text.
///
/// Returns: `PegLoadResult` reporting success, rules loaded, or error offset and message; release with `free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// auto meta = buildPegMetaGrammar();
/// scope(exit) parse.grammar.free(meta);
/// auto compiledMeta = parse.grammar.compileGrammar(meta);
/// scope(exit) parse.grammar.free(compiledMeta);
/// parse.grammar.Grammar target;
/// scope(exit) parse.grammar.free(target);
/// auto loaded = parsePegWithMeta(target, compiledMeta, "word <- [a-z]+\n");
/// scope(exit) free(loaded);
/// assert(loaded.ok);
/// assert(loaded.rulesLoaded == 1);
/// ---
PegLoadResult parsePegWithMeta(ref parse.grammar.Grammar grammar, ref const parse.grammar.CompiledGrammar metaGrammar, const(char)[] source) @trusted {
	assert(parse.grammar.validateInvariants(grammar), "grammar invariants hold before parsePegWithMeta");
	assert(metaGrammar.ok, "compiled meta-grammar must be valid");

	PegLoadResult result;
	if (source.length > maxPegSourceSize) {
		setLoadError(result, 0, "PEG source exceeds maximum size");
		return result;
	}
	parse.vm.ParseOptions options;
	options.repair = parse.vm.RepairPolicy.disabled;
	auto parsed = parse.vm.parseDocument(metaGrammar, source, options);
	scope(exit) parse.vm.free(parsed);
	if (parsed.allocationFailed) {
		setLoadError(result, 0, "allocation refused while parsing PEG grammar");
		return result;
	}
	if (!parsed.ok) {
		copyFirstDiagnosticError(parsed.tree.store, parsed.tree.root, result);
		return result;
	}
	return lowerPegCst(grammar, metaGrammar, parsed.tree.store, parsed.tree.root);
}

/// Lowers an already-parsed ECRS PEG CST stored in `store` under `root` into `grammar`.
///
/// Params:
///   grammar = Target grammar populated or extended in place.
///   metaGrammar = Compiled PEG meta-grammar used to parse the CST.
///   store = ECRS store holding the parsed PEG CST.
///   root = Root CST entity of the parsed `.peg` document.
///
/// Returns: `PegLoadResult` reporting success, rules loaded, or lowering error; release with `free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.vm;
/// auto meta = buildPegMetaGrammar();
/// scope(exit) parse.grammar.free(meta);
/// auto compiledMeta = parse.grammar.compileGrammar(meta);
/// scope(exit) parse.grammar.free(compiledMeta);
/// auto parsed = parse.vm.parseDocument(compiledMeta, "item <- 'ok'\n");
/// scope(exit) parse.vm.free(parsed);
/// parse.grammar.Grammar target;
/// scope(exit) parse.grammar.free(target);
/// auto loaded = lowerPegCst(target, compiledMeta, parsed.tree.store, parsed.tree.root);
/// scope(exit) free(loaded);
/// assert(loaded.ok);
/// assert(loaded.rulesLoaded == 1);
/// ---
PegLoadResult lowerPegCst(ref parse.grammar.Grammar grammar, ref const parse.grammar.CompiledGrammar metaGrammar, ref const ecrs.context.Context store, ecrs.registry.EntityId root) @trusted {
	assert(parse.grammar.validateInvariants(grammar), "grammar invariants hold before lowerPegCst");
	assert(metaGrammar.ok, "compiled meta-grammar must be valid");

	PegLoadResult result;
	if (root == ecrs.registry.invalidEntity) {
		setLoadError(result, 0, "empty PEG CST root");
		return result;
	}
	LowerContext lower = LowerContext(&grammar, &metaGrammar, &store, root, resolveMetaIds(metaGrammar), false);
	const kids = parse.cst.childrenOf(store, root);
	foreach (child; kids) {
		immutable node = parse.cst.syntaxNodeOf(store, child);
		if (node.ruleId == lower.ids.ruleDef) {
			if (!lowerRuleDef(lower, child, result)) return result;
			result.rulesLoaded += 1;
		} else if (lower.ids.fixitDef != parse.grammar.invalidRule && node.ruleId == lower.ids.fixitDef) {
			if (!lowerFixitDef(lower, child, result)) return result;
			result.fixitsLoaded += 1;
		}
	}
	if (result.rulesLoaded == 0 && result.fixitsLoaded == 0) {
		setLoadError(result, 0, "PEG source defines no rules or fix-its");
		return result;
	}
	result.ok = !lower.failed;

	assert(parse.grammar.validateInvariants(grammar), "grammar invariants hold after lowerPegCst");
	return result;
}


// --- helpers: bootstrap PEG meta-grammar construction ------------------------

private struct MetaRuleIds {
	parse.grammar.RuleId grammar = parse.grammar.invalidRule;
	parse.grammar.RuleId ruleDef = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitDef = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitHeader = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitField = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitSampleField = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitSample = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitKeyValue = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitKey = parse.grammar.invalidRule;
	parse.grammar.RuleId fixitValue = parse.grammar.invalidRule;
	parse.grammar.RuleId attribute = parse.grammar.invalidRule;
	parse.grammar.RuleId attrArgs = parse.grammar.invalidRule;
	parse.grammar.RuleId attrItem = parse.grammar.invalidRule;
	parse.grammar.RuleId attrKeyValue = parse.grammar.invalidRule;
	parse.grammar.RuleId prattItem = parse.grammar.invalidRule;
	parse.grammar.RuleId prattTier = parse.grammar.invalidRule;
	parse.grammar.RuleId prattArm = parse.grammar.invalidRule;
	parse.grammar.RuleId actionBlock = parse.grammar.invalidRule;
	parse.grammar.RuleId actionBody = parse.grammar.invalidRule;
	parse.grammar.RuleId actionNested = parse.grammar.invalidRule;
	parse.grammar.RuleId actionComment = parse.grammar.invalidRule;
	parse.grammar.RuleId actionString = parse.grammar.invalidRule;
	parse.grammar.RuleId choice = parse.grammar.invalidRule;
	parse.grammar.RuleId sequence = parse.grammar.invalidRule;
	parse.grammar.RuleId ruleHeader = parse.grammar.invalidRule;
	parse.grammar.RuleId prefix = parse.grammar.invalidRule;
	parse.grammar.RuleId andPred = parse.grammar.invalidRule;
	parse.grammar.RuleId notPred = parse.grammar.invalidRule;
	parse.grammar.RuleId cutExpr = parse.grammar.invalidRule;
	parse.grammar.RuleId postfix = parse.grammar.invalidRule;
	parse.grammar.RuleId postfixOp = parse.grammar.invalidRule;
	parse.grammar.RuleId starOp = parse.grammar.invalidRule;
	parse.grammar.RuleId plusOp = parse.grammar.invalidRule;
	parse.grammar.RuleId optOp = parse.grammar.invalidRule;
	parse.grammar.RuleId recoverOp = parse.grammar.invalidRule;
	parse.grammar.RuleId recoverBody = parse.grammar.invalidRule;
	parse.grammar.RuleId primary = parse.grammar.invalidRule;
	parse.grammar.RuleId group = parse.grammar.invalidRule;
	parse.grammar.RuleId anyDot = parse.grammar.invalidRule;
	parse.grammar.RuleId stringTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId classTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId unicodeTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId ruleRef = parse.grammar.invalidRule;
	parse.grammar.RuleId ident = parse.grammar.invalidRule;
	parse.grammar.RuleId attrName = parse.grammar.invalidRule;
	parse.grammar.RuleId attrKey = parse.grammar.invalidRule;
	parse.grammar.RuleId attrValue = parse.grammar.invalidRule;
	parse.grammar.RuleId tierName = parse.grammar.invalidRule;
	parse.grammar.RuleId fixity = parse.grammar.invalidRule;
	parse.grammar.RuleId labelName = parse.grammar.invalidRule;
	parse.grammar.RuleId stringLit = parse.grammar.invalidRule;
	parse.grammar.RuleId charClass = parse.grammar.invalidRule;
	parse.grammar.RuleId unicodeClass = parse.grammar.invalidRule;
	parse.grammar.RuleId spacing = parse.grammar.invalidRule;
}

private MetaRuleIds allocateMetaRuleIds(ref parse.grammar.Grammar meta) {
	MetaRuleIds ids;
	ids.grammar = parse.grammar.addRule(meta, "Grammar");
	ids.ruleDef = parse.grammar.addRule(meta, "RuleDef");
	ids.fixitDef = parse.grammar.addRule(meta, "FixitDef");
	ids.fixitHeader = parse.grammar.addRule(meta, "FixitHeader");
	ids.fixitField = parse.grammar.addRule(meta, "FixitField");
	ids.fixitSampleField = parse.grammar.addRule(meta, "FixitSampleField");
	ids.fixitSample = parse.grammar.addRule(meta, "FixitSample");
	ids.fixitKeyValue = parse.grammar.addRule(meta, "FixitKeyValue");
	ids.fixitKey = parse.grammar.addRule(meta, "FixitKey");
	ids.fixitValue = parse.grammar.addRule(meta, "FixitValue");
	ids.attribute = parse.grammar.addRule(meta, "Attribute");
	ids.attrArgs = parse.grammar.addRule(meta, "AttrArgs");
	ids.attrItem = parse.grammar.addRule(meta, "AttrItem");
	ids.attrKeyValue = parse.grammar.addRule(meta, "AttrKeyValue");
	ids.prattItem = parse.grammar.addRule(meta, "PrattItem");
	ids.prattTier = parse.grammar.addRule(meta, "PrattTier");
	ids.prattArm = parse.grammar.addRule(meta, "PrattArm");
	ids.actionBlock = parse.grammar.addRule(meta, "ActionBlock");
	ids.actionBody = parse.grammar.addRule(meta, "ActionBody");
	ids.actionNested = parse.grammar.addRule(meta, "ActionNested");
	ids.actionComment = parse.grammar.addRule(meta, "ActionComment");
	ids.actionString = parse.grammar.addRule(meta, "ActionString");
	ids.choice = parse.grammar.addRule(meta, "Choice");
	ids.sequence = parse.grammar.addRule(meta, "Sequence");
	ids.ruleHeader = parse.grammar.addRule(meta, "RuleHeader");
	ids.prefix = parse.grammar.addRule(meta, "Prefix");
	ids.andPred = parse.grammar.addRule(meta, "AndPred");
	ids.notPred = parse.grammar.addRule(meta, "NotPred");
	ids.cutExpr = parse.grammar.addRule(meta, "CutExpr");
	ids.postfix = parse.grammar.addRule(meta, "Postfix");
	ids.postfixOp = parse.grammar.addRule(meta, "PostfixOp");
	ids.starOp = parse.grammar.addRule(meta, "StarOp");
	ids.plusOp = parse.grammar.addRule(meta, "PlusOp");
	ids.optOp = parse.grammar.addRule(meta, "OptOp");
	ids.recoverOp = parse.grammar.addRule(meta, "RecoverOp");
	ids.recoverBody = parse.grammar.addRule(meta, "RecoverBody");
	ids.primary = parse.grammar.addRule(meta, "Primary");
	ids.group = parse.grammar.addRule(meta, "Group");
	ids.anyDot = parse.grammar.addRule(meta, "AnyDot");
	ids.stringTerm = parse.grammar.addRule(meta, "StringTerm");
	ids.classTerm = parse.grammar.addRule(meta, "ClassTerm");
	ids.unicodeTerm = parse.grammar.addRule(meta, "UnicodeTerm");
	ids.ruleRef = parse.grammar.addRule(meta, "RuleRef");
	ids.ident = parse.grammar.addRule(meta, "Ident");
	ids.attrName = parse.grammar.addRule(meta, "AttrName");
	ids.attrKey = parse.grammar.addRule(meta, "AttrKey");
	ids.attrValue = parse.grammar.addRule(meta, "AttrValue");
	ids.tierName = parse.grammar.addRule(meta, "TierName");
	ids.fixity = parse.grammar.addRule(meta, "Fixity");
	ids.labelName = parse.grammar.addRule(meta, "LabelName");
	ids.stringLit = parse.grammar.addRule(meta, "StringLit");
	ids.charClass = parse.grammar.addRule(meta, "CharClass");
	ids.unicodeClass = parse.grammar.addRule(meta, "UnicodeClass");
	ids.spacing = parse.grammar.addRule(meta, "Spacing");
	return ids;
}

private MetaRuleIds resolveMetaIds(ref const parse.grammar.CompiledGrammar meta) {
	MetaRuleIds ids;
	ids.grammar = parse.grammar.findCompiledRule(meta, "Grammar");
	ids.ruleDef = parse.grammar.findCompiledRule(meta, "RuleDef");
	ids.fixitDef = parse.grammar.findCompiledRule(meta, "FixitDef");
	ids.fixitHeader = parse.grammar.findCompiledRule(meta, "FixitHeader");
	ids.fixitField = parse.grammar.findCompiledRule(meta, "FixitField");
	ids.fixitSampleField = parse.grammar.findCompiledRule(meta, "FixitSampleField");
	ids.fixitSample = parse.grammar.findCompiledRule(meta, "FixitSample");
	ids.fixitKeyValue = parse.grammar.findCompiledRule(meta, "FixitKeyValue");
	ids.fixitKey = parse.grammar.findCompiledRule(meta, "FixitKey");
	ids.fixitValue = parse.grammar.findCompiledRule(meta, "FixitValue");
	ids.attribute = parse.grammar.findCompiledRule(meta, "Attribute");
	ids.attrArgs = parse.grammar.findCompiledRule(meta, "AttrArgs");
	ids.attrItem = parse.grammar.findCompiledRule(meta, "AttrItem");
	ids.attrKeyValue = parse.grammar.findCompiledRule(meta, "AttrKeyValue");
	ids.prattItem = parse.grammar.findCompiledRule(meta, "PrattItem");
	ids.prattTier = parse.grammar.findCompiledRule(meta, "PrattTier");
	ids.prattArm = parse.grammar.findCompiledRule(meta, "PrattArm");
	ids.actionBlock = parse.grammar.findCompiledRule(meta, "ActionBlock");
	ids.actionBody = parse.grammar.findCompiledRule(meta, "ActionBody");
	ids.actionNested = parse.grammar.findCompiledRule(meta, "ActionNested");
	ids.actionComment = parse.grammar.findCompiledRule(meta, "ActionComment");
	ids.actionString = parse.grammar.findCompiledRule(meta, "ActionString");
	ids.choice = parse.grammar.findCompiledRule(meta, "Choice");
	ids.sequence = parse.grammar.findCompiledRule(meta, "Sequence");
	ids.ruleHeader = parse.grammar.findCompiledRule(meta, "RuleHeader");
	ids.prefix = parse.grammar.findCompiledRule(meta, "Prefix");
	ids.andPred = parse.grammar.findCompiledRule(meta, "AndPred");
	ids.notPred = parse.grammar.findCompiledRule(meta, "NotPred");
	ids.cutExpr = parse.grammar.findCompiledRule(meta, "CutExpr");
	ids.postfix = parse.grammar.findCompiledRule(meta, "Postfix");
	ids.postfixOp = parse.grammar.findCompiledRule(meta, "PostfixOp");
	ids.starOp = parse.grammar.findCompiledRule(meta, "StarOp");
	ids.plusOp = parse.grammar.findCompiledRule(meta, "PlusOp");
	ids.optOp = parse.grammar.findCompiledRule(meta, "OptOp");
	ids.recoverOp = parse.grammar.findCompiledRule(meta, "RecoverOp");
	ids.recoverBody = parse.grammar.findCompiledRule(meta, "RecoverBody");
	ids.primary = parse.grammar.findCompiledRule(meta, "Primary");
	ids.group = parse.grammar.findCompiledRule(meta, "Group");
	ids.anyDot = parse.grammar.findCompiledRule(meta, "AnyDot");
	ids.stringTerm = parse.grammar.findCompiledRule(meta, "StringTerm");
	ids.classTerm = parse.grammar.findCompiledRule(meta, "ClassTerm");
	ids.unicodeTerm = parse.grammar.findCompiledRule(meta, "UnicodeTerm");
	ids.ruleRef = parse.grammar.findCompiledRule(meta, "RuleRef");
	ids.ident = parse.grammar.findCompiledRule(meta, "Ident");
	ids.attrName = parse.grammar.findCompiledRule(meta, "AttrName");
	ids.attrKey = parse.grammar.findCompiledRule(meta, "AttrKey");
	ids.attrValue = parse.grammar.findCompiledRule(meta, "AttrValue");
	ids.tierName = parse.grammar.findCompiledRule(meta, "TierName");
	ids.fixity = parse.grammar.findCompiledRule(meta, "Fixity");
	ids.labelName = parse.grammar.findCompiledRule(meta, "LabelName");
	ids.stringLit = parse.grammar.findCompiledRule(meta, "StringLit");
	ids.charClass = parse.grammar.findCompiledRule(meta, "CharClass");
	ids.unicodeClass = parse.grammar.findCompiledRule(meta, "UnicodeClass");
	ids.spacing = parse.grammar.findCompiledRule(meta, "Spacing");
	return ids;
}

private parse.grammar.ExprId seqOf(size_t count)(ref parse.grammar.Grammar meta, parse.grammar.ExprId[count] items) {
	foreach (item; items)
		if (item == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	return parse.grammar.exprSequence(meta, items[]);
}

private parse.grammar.ExprId choiceOf(size_t count)(ref parse.grammar.Grammar meta, parse.grammar.ExprId[count] items) {
	foreach (item; items)
		if (item == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	return parse.grammar.exprChoice(meta, items[]);
}

private parse.grammar.ExprId buildQuotedBody(ref parse.grammar.Grammar meta, const(char)[] quote) {
	immutable openQuote = parse.grammar.exprLiteral(meta, quote);
	immutable closeQuote = parse.grammar.exprLiteral(meta, quote);
	immutable backslash = parse.grammar.exprLiteral(meta, "\\");
	immutable anyChar = parse.grammar.exprAnyChar(meta);
	immutable notClose = parse.grammar.exprNot(meta, closeQuote);
	if (openQuote == parse.grammar.invalidExpr || backslash == parse.grammar.invalidExpr || anyChar == parse.grammar.invalidExpr || notClose == parse.grammar.invalidExpr)
		return parse.grammar.invalidExpr;
	immutable escaped = seqOf(meta, [backslash, anyChar]);
	immutable plain = seqOf(meta, [notClose, anyChar]);
	immutable inner = parse.grammar.exprZeroOrMore(meta, choiceOf(meta, [escaped, plain]));
	return seqOf(meta, [openQuote, inner, closeQuote]);
}

private bool defineMetaLexicalRules(ref parse.grammar.Grammar meta, MetaRuleIds ids) {
	static immutable uint[2][3] identStart = [['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][4] identContinue = [['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][5] attrValueContinue = [['.', '.'], ['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][4] wsChars = [['\t', '\t'], ['\n', '\n'], ['\r', '\r'], [' ', ' ']];
	static immutable uint[2][2] eolChars = [['\n', '\n'], ['\r', '\r']];

	immutable identExpr = seqOf(meta, [parse.grammar.exprCharClass(meta, identStart[]), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprCharClass(meta, identContinue[]))]);
	immutable attrValueExpr = seqOf(meta, [parse.grammar.exprCharClass(meta, identStart[]), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprCharClass(meta, attrValueContinue[]))]);
	immutable singleQuoted = buildQuotedBody(meta, "'");
	immutable doubleQuoted = buildQuotedBody(meta, "\"");
	immutable stringExpr = choiceOf(meta, [singleQuoted, doubleQuoted]);

	immutable classEscape = seqOf(meta, [parse.grammar.exprLiteral(meta, "\\"), parse.grammar.exprAnyChar(meta)]);
	immutable classPlain = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, "]")), parse.grammar.exprAnyChar(meta)]);
	immutable classExpr = seqOf(meta, [
		parse.grammar.exprLiteral(meta, "["),
		parse.grammar.exprOptional(meta, parse.grammar.exprLiteral(meta, "^")),
		parse.grammar.exprZeroOrMore(meta, choiceOf(meta, [classEscape, classPlain])),
		parse.grammar.exprLiteral(meta, "]"),
	]);

	immutable commentChar = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, eolChars[])), parse.grammar.exprAnyChar(meta)]);
	immutable comment = seqOf(meta, [parse.grammar.exprLiteral(meta, "#"), parse.grammar.exprZeroOrMore(meta, commentChar)]);
	immutable spacingExpr = parse.grammar.exprZeroOrMore(meta, choiceOf(meta, [parse.grammar.exprCharClass(meta, wsChars[]), comment]));

	if (identExpr == parse.grammar.invalidExpr || attrValueExpr == parse.grammar.invalidExpr || stringExpr == parse.grammar.invalidExpr || classExpr == parse.grammar.invalidExpr || spacingExpr == parse.grammar.invalidExpr)
		return false;
	parse.grammar.setRuleBody(meta, ids.ident, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrName, identExpr);
	parse.grammar.setRuleBody(meta, ids.fixitKey, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrKey, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrValue, attrValueExpr);
	parse.grammar.setRuleBody(meta, ids.tierName, identExpr);
	parse.grammar.setRuleBody(meta, ids.labelName, identExpr);
	immutable fixityWord = choiceOf(meta, [
		parse.grammar.exprLiteral(meta, "postfix"),
		parse.grammar.exprLiteral(meta, "prefix"),
		parse.grammar.exprLiteral(meta, "nonassoc"),
		parse.grammar.exprLiteral(meta, "right"),
		parse.grammar.exprLiteral(meta, "left"),
	]);
	immutable fixityExpr = seqOf(meta, [fixityWord, parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, identContinue[]))]);
	if (fixityExpr == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ids.fixity, fixityExpr);
	static immutable uint[2][2] unicodeKind = [['P', 'P'], ['p', 'p']];
	static immutable uint[2][6] unicodeNameChars = [[' ', ' '], ['-', '-'], ['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	immutable unicodeExpr = seqOf(meta, [
		parse.grammar.exprLiteral(meta, "\\"),
		parse.grammar.exprCharClass(meta, unicodeKind[]),
		parse.grammar.exprLiteral(meta, "{"),
		parse.grammar.exprOneOrMore(meta, parse.grammar.exprCharClass(meta, unicodeNameChars[])),
		parse.grammar.exprLiteral(meta, "}"),
	]);
	if (unicodeExpr == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ids.stringLit, stringExpr);
	parse.grammar.setRuleBody(meta, ids.charClass, classExpr);
	parse.grammar.setRuleBody(meta, ids.unicodeClass, unicodeExpr);
	parse.grammar.setRuleBody(meta, ids.spacing, spacingExpr);
	return true;
}

private bool setRuleSeq(size_t count)(ref parse.grammar.Grammar meta, parse.grammar.RuleId ruleId, parse.grammar.ExprId[count] items) {
	immutable created = seqOf(meta, items);
	if (created == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ruleId, created);
	return true;
}

private bool setRuleChoice(size_t count)(ref parse.grammar.Grammar meta, parse.grammar.RuleId ruleId, parse.grammar.ExprId[count] items) {
	immutable created = choiceOf(meta, items);
	if (created == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ruleId, created);
	return true;
}

private bool defineMetaSyntaxRules(ref parse.grammar.Grammar meta, MetaRuleIds ids) {
	immutable ws = parse.grammar.exprRuleRef(meta, ids.spacing);
	immutable eof = parse.grammar.exprNot(meta, parse.grammar.exprAnyChar(meta));

	immutable topItem = choiceOf(meta, [parse.grammar.exprRuleRef(meta, ids.fixitDef), parse.grammar.exprRuleRef(meta, ids.ruleDef)]);
	if (!setRuleSeq(meta, ids.grammar, [ws, parse.grammar.exprOneOrMore(meta, topItem), eof])) return false;
	if (!setRuleSeq(meta, ids.ruleDef, [parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.attribute)), parse.grammar.exprRuleRef(meta, ids.ident), ws, parse.grammar.exprLiteral(meta, "<-"), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.actionBlock)), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.prattItem))])) return false;
	if (!defineMetaFixitRules(meta, ids, ws)) return false;
	if (!setRuleSeq(meta, ids.attribute, [parse.grammar.exprLiteral(meta, "@"), parse.grammar.exprRuleRef(meta, ids.attrName), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.attrArgs)), ws])) return false;
	if (!defineMetaPrattRules(meta, ids, ws)) return false;
	if (!defineMetaActionRules(meta, ids, ws)) return false;

	immutable choiceTail = seqOf(meta, [parse.grammar.exprLiteral(meta, "/"), ws, parse.grammar.exprRuleRef(meta, ids.sequence)]);
	if (!setRuleSeq(meta, ids.choice, [parse.grammar.exprRuleRef(meta, ids.sequence), parse.grammar.exprZeroOrMore(meta, choiceTail)])) return false;
	immutable seqItem = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprRuleRef(meta, ids.ruleHeader)), parse.grammar.exprRuleRef(meta, ids.prefix)]);
	if (seqItem == parse.grammar.invalidExpr) return false;
	immutable seqBody = parse.grammar.exprZeroOrMore(meta, seqItem);
	if (seqBody == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ids.sequence, seqBody);

	immutable headerRule = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.ident), ws, parse.grammar.exprLiteral(meta, "<-")]);
	if (!setRuleChoice(meta, ids.ruleHeader, [parse.grammar.exprLiteral(meta, "@"), parse.grammar.exprLiteral(meta, "--"), parse.grammar.exprLiteral(meta, "|"), headerRule])) return false;

	return defineMetaExpressionRules(meta, ids, ws);
}

private bool defineMetaFixitRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	static immutable uint[2][4] identContinue = [['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	immutable notIdentContinue = parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, identContinue[]));
	if (notIdentContinue == parse.grammar.invalidExpr) return false;

	if (!setRuleSeq(meta, ids.fixitDef, [
		parse.grammar.exprLiteral(meta, "@fixit"),
		notIdentContinue,
		ws,
		parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.fixitHeader)),
		parse.grammar.exprLiteral(meta, "{"),
		ws,
		parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.fixitField)),
		parse.grammar.exprLiteral(meta, "}"),
		ws,
	])) return false;
	if (!setRuleSeq(meta, ids.fixitHeader, [
		parse.grammar.exprLiteral(meta, "("),
		ws,
		parse.grammar.exprRuleRef(meta, ids.fixitValue),
		ws,
		parse.grammar.exprLiteral(meta, ")"),
		ws,
	])) return false;
	immutable fieldBody = choiceOf(meta, [
		parse.grammar.exprRuleRef(meta, ids.fixitSampleField),
		parse.grammar.exprRuleRef(meta, ids.fixitKeyValue),
	]);
	immutable fieldSeparator = parse.grammar.exprOptional(meta, choiceOf(meta, [
		parse.grammar.exprLiteral(meta, ","),
		parse.grammar.exprLiteral(meta, ";"),
	]));
	if (!setRuleSeq(meta, ids.fixitField, [fieldBody, fieldSeparator, ws])) return false;
	immutable sampleTail = seqOf(meta, [
		parse.grammar.exprLiteral(meta, ","),
		ws,
		parse.grammar.exprRuleRef(meta, ids.fixitSample),
	]);
	if (!setRuleSeq(meta, ids.fixitSampleField, [
		parse.grammar.exprLiteral(meta, "sample"),
		notIdentContinue,
		ws,
		parse.grammar.exprLiteral(meta, ":"),
		ws,
		parse.grammar.exprRuleRef(meta, ids.fixitSample),
		parse.grammar.exprZeroOrMore(meta, sampleTail),
	])) return false;
	if (!setRuleSeq(meta, ids.fixitSample, [
		parse.grammar.exprRuleRef(meta, ids.ident),
		ws,
		parse.grammar.exprLiteral(meta, "="),
		ws,
		parse.grammar.exprRuleRef(meta, ids.stringLit),
		ws,
	])) return false;
	if (!setRuleSeq(meta, ids.fixitKeyValue, [
		parse.grammar.exprRuleRef(meta, ids.fixitKey),
		ws,
		parse.grammar.exprLiteral(meta, ":"),
		ws,
		parse.grammar.exprRuleRef(meta, ids.fixitValue),
		ws,
	])) return false;
	return setRuleChoice(meta, ids.fixitValue, [
		parse.grammar.exprRuleRef(meta, ids.stringLit),
		parse.grammar.exprRuleRef(meta, ids.attrValue),
	]);
}

private bool defineMetaPrattRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	immutable argTail = seqOf(meta, [parse.grammar.exprLiteral(meta, ","), ws, parse.grammar.exprRuleRef(meta, ids.attrItem)]);
	if (!setRuleSeq(meta, ids.attrArgs, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.attrItem), parse.grammar.exprZeroOrMore(meta, argTail), parse.grammar.exprLiteral(meta, ")")])) return false;
	immutable plainArg = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.attrValue), ws]);
	if (!setRuleChoice(meta, ids.attrItem, [parse.grammar.exprRuleRef(meta, ids.attrKeyValue), plainArg])) return false;
	if (!setRuleSeq(meta, ids.attrKeyValue, [parse.grammar.exprRuleRef(meta, ids.attrKey), ws, parse.grammar.exprLiteral(meta, ":"), ws, parse.grammar.exprRuleRef(meta, ids.attrValue), ws])) return false;

	if (!setRuleChoice(meta, ids.prattItem, [parse.grammar.exprRuleRef(meta, ids.prattTier), parse.grammar.exprRuleRef(meta, ids.prattArm)])) return false;
	immutable tierLabel = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.tierName), ws, parse.grammar.exprLiteral(meta, ":"), ws]);
	if (!setRuleSeq(meta, ids.prattTier, [parse.grammar.exprLiteral(meta, "--"), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprLiteral(meta, "-")), ws, parse.grammar.exprOptional(meta, tierLabel)])) return false;
	return setRuleSeq(meta, ids.prattArm, [
		parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.attribute)),
		parse.grammar.exprLiteral(meta, "|"),
		ws,
		parse.grammar.exprRuleRef(meta, ids.fixity),
		ws,
		parse.grammar.exprRuleRef(meta, ids.ident),
		ws,
		parse.grammar.exprLiteral(meta, "<-"),
		ws,
		parse.grammar.exprRuleRef(meta, ids.choice),
		parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.actionBlock)),
	]);
}

private bool defineMetaExpressionRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	if (!setRuleChoice(meta, ids.prefix, [parse.grammar.exprRuleRef(meta, ids.andPred), parse.grammar.exprRuleRef(meta, ids.notPred), parse.grammar.exprRuleRef(meta, ids.cutExpr), parse.grammar.exprRuleRef(meta, ids.postfix)])) return false;
	if (!setRuleSeq(meta, ids.andPred, [parse.grammar.exprLiteral(meta, "&"), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;
	if (!setRuleSeq(meta, ids.notPred, [parse.grammar.exprLiteral(meta, "!"), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;
	if (!setRuleSeq(meta, ids.cutExpr, [parse.grammar.exprLiteral(meta, "^"), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.labelName)), ws])) return false;

	if (!setRuleSeq(meta, ids.postfix, [parse.grammar.exprRuleRef(meta, ids.primary), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.postfixOp))])) return false;
	if (!setRuleChoice(meta, ids.postfixOp, [parse.grammar.exprRuleRef(meta, ids.starOp), parse.grammar.exprRuleRef(meta, ids.plusOp), parse.grammar.exprRuleRef(meta, ids.optOp), parse.grammar.exprRuleRef(meta, ids.recoverOp)])) return false;
	if (!setRuleSeq(meta, ids.starOp, [parse.grammar.exprLiteral(meta, "*"), ws])) return false;
	if (!setRuleSeq(meta, ids.plusOp, [parse.grammar.exprLiteral(meta, "+"), ws])) return false;
	if (!setRuleSeq(meta, ids.optOp, [parse.grammar.exprLiteral(meta, "?"), ws])) return false;
	if (!setRuleSeq(meta, ids.recoverOp, [parse.grammar.exprLiteral(meta, "~"), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.labelName)), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.recoverBody)), ws])) return false;
	if (!setRuleSeq(meta, ids.recoverBody, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprLiteral(meta, ")"), ws])) return false;

	if (!setRuleChoice(meta, ids.primary, [parse.grammar.exprRuleRef(meta, ids.group), parse.grammar.exprRuleRef(meta, ids.anyDot), parse.grammar.exprRuleRef(meta, ids.stringTerm), parse.grammar.exprRuleRef(meta, ids.classTerm), parse.grammar.exprRuleRef(meta, ids.unicodeTerm), parse.grammar.exprRuleRef(meta, ids.ruleRef)])) return false;
	if (!setRuleSeq(meta, ids.group, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprLiteral(meta, ")"), ws])) return false;
	if (!setRuleSeq(meta, ids.anyDot, [parse.grammar.exprLiteral(meta, "."), ws])) return false;
	if (!setRuleSeq(meta, ids.stringTerm, [parse.grammar.exprRuleRef(meta, ids.stringLit), ws])) return false;
	if (!setRuleSeq(meta, ids.classTerm, [parse.grammar.exprRuleRef(meta, ids.charClass), ws])) return false;
	if (!setRuleSeq(meta, ids.unicodeTerm, [parse.grammar.exprRuleRef(meta, ids.unicodeClass), ws])) return false;
	return setRuleSeq(meta, ids.ruleRef, [parse.grammar.exprRuleRef(meta, ids.ident), ws]);
}

private bool defineMetaActionRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	static immutable uint[2][2] braceChars = [['{', '{'], ['}', '}']];
	static immutable uint[2][2] eolChars = [['\n', '\n'], ['\r', '\r']];
	static immutable uint[2][3] charExclude = [['\n', '\n'], ['\r', '\r'], ['\'', '\'']];

	immutable anyChar = parse.grammar.exprAnyChar(meta);
	immutable lineCommentChar = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, eolChars[])), anyChar]);
	immutable lineComment = seqOf(meta, [parse.grammar.exprLiteral(meta, "//"), parse.grammar.exprZeroOrMore(meta, lineCommentChar)]);
	immutable blockCommentChar = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, "*/")), anyChar]);
	immutable blockComment = seqOf(meta, [parse.grammar.exprLiteral(meta, "/*"), parse.grammar.exprZeroOrMore(meta, blockCommentChar), parse.grammar.exprLiteral(meta, "*/")]);
	if (!setRuleChoice(meta, ids.actionComment, [lineComment, blockComment])) return false;

	immutable doubleQuoted = buildQuotedBody(meta, "\"");
	immutable escapedChar = seqOf(meta, [parse.grammar.exprLiteral(meta, "\\"), anyChar]);
	immutable plainChar = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, charExclude[])), anyChar]);
	immutable charLit = seqOf(meta, [parse.grammar.exprLiteral(meta, "'"), choiceOf(meta, [escapedChar, plainChar]), parse.grammar.exprLiteral(meta, "'")]);
	if (!setRuleChoice(meta, ids.actionString, [doubleQuoted, charLit])) return false;

	immutable plainByte = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, braceChars[])), anyChar]);
	immutable bodyItem = choiceOf(meta, [
		parse.grammar.exprRuleRef(meta, ids.actionNested),
		parse.grammar.exprRuleRef(meta, ids.actionComment),
		parse.grammar.exprRuleRef(meta, ids.actionString),
		plainByte,
	]);
	if (bodyItem == parse.grammar.invalidExpr) return false;
	immutable bodyExpr = parse.grammar.exprZeroOrMore(meta, bodyItem);
	if (bodyExpr == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(meta, ids.actionBody, bodyExpr);

	if (!setRuleSeq(meta, ids.actionNested, [parse.grammar.exprLiteral(meta, "{"), parse.grammar.exprRuleRef(meta, ids.actionBody), parse.grammar.exprLiteral(meta, "}")])) return false;
	return setRuleSeq(meta, ids.actionBlock, [parse.grammar.exprLiteral(meta, "{"), parse.grammar.exprRuleRef(meta, ids.actionBody), parse.grammar.exprLiteral(meta, "}"), ws]);
}

private void configureMetaAnnotations(ref parse.grammar.Grammar meta, MetaRuleIds ids) {
	parse.grammar.setRuleTopLevel(meta, ids.ruleDef, parse.grammar.TopLevelPolicy.topLevelItem);
	parse.grammar.setRuleRole(meta, ids.ruleDef, parse.grammar.RuleRole.symbol);
	parse.grammar.setRuleTopLevel(meta, ids.fixitDef, parse.grammar.TopLevelPolicy.topLevelItem);
	parse.grammar.setRuleDelimiter(meta, ids.fixitDef, parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleDelimiter(meta, ids.fixitHeader, parse.grammar.DelimiterKind.parens);
	parse.grammar.setRuleDelimiter(meta, ids.attrArgs, parse.grammar.DelimiterKind.parens);
	parse.grammar.setRuleDelimiter(meta, ids.actionBlock, parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleDelimiter(meta, ids.actionNested, parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleRole(meta, ids.actionComment, parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleSemantic(meta, ids.actionComment, parse.grammar.SemanticKind.comment);
	parse.grammar.setRuleRole(meta, ids.actionString, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.actionString, parse.grammar.SemanticKind.string_);
	parse.grammar.setRuleDelimiter(meta, ids.group, parse.grammar.DelimiterKind.parens);
	parse.grammar.setRuleDelimiter(meta, ids.recoverBody, parse.grammar.DelimiterKind.parens);
	parse.grammar.setRuleRole(meta, ids.ident, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.ident, parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleRole(meta, ids.attrName, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.attrName, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.fixitKey, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.fixitKey, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.attrKey, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.attrKey, parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleRole(meta, ids.attrValue, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.attrValue, parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleRole(meta, ids.tierName, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.tierName, parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleRole(meta, ids.fixity, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.fixity, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.labelName, parse.grammar.RuleRole.token);
	parse.grammar.setRuleRole(meta, ids.stringLit, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.stringLit, parse.grammar.SemanticKind.string_);
	parse.grammar.setRuleRole(meta, ids.charClass, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.charClass, parse.grammar.SemanticKind.string_);
	parse.grammar.setRuleRole(meta, ids.unicodeClass, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.unicodeClass, parse.grammar.SemanticKind.string_);
	parse.grammar.setRuleRole(meta, ids.spacing, parse.grammar.RuleRole.trivia);
	parse.grammar.setTriviaRule(meta, ids.spacing);
}


// --- helpers: lowering ECRS CST -> Grammar IR --------------------------------

private struct LowerContext {
	parse.grammar.Grammar* target;
	const(parse.grammar.CompiledGrammar)* meta;
	const(ecrs.context.Context)* store;
	ecrs.registry.EntityId root;
	MetaRuleIds ids;
	bool failed;
}

private struct RuleAttributes {
	const(char)[] actionName = null;
	const(char)[] prattTriviaRuleName = null;
	const(char)[] extendTargetRule = null;
	const(char)[] extendAnchorName = null;
	parse.grammar.RuleRole role = parse.grammar.RuleRole.syntax;
	parse.grammar.SemanticKind semanticKind = parse.grammar.SemanticKind.none;
	parse.grammar.DelimiterKind delimiter = parse.grammar.DelimiterKind.none;
	parse.grammar.TopLevelPolicy topLevel = parse.grammar.TopLevelPolicy.normal;
	parse.grammar.PrattTriviaMode prattTriviaMode = parse.grammar.PrattTriviaMode.useGrammarTrivia;
	parse.grammar.OperatorKind extendFixity = parse.grammar.OperatorKind.infixLeft;
	parse.grammar.PrattAnchorKind extendAnchor = parse.grammar.PrattAnchorKind.top;
	bool hasRole = false;
	bool hasSemantic = false;
	bool hasDelimiter = false;
	bool hasTopLevel = false;
	bool hasAction = false;
	bool hasPratt = false;
	bool hasExtend = false;
}

private struct AttrArgument {
	const(char)[] key = null;
	const(char)[] value = null;
}

private void setLoadError(ref PegLoadResult result, size_t offset, const(char)[] message) {
	if (fp.string.size(result.errorMessage) > 0) return;
	result.errorOffset = offset;
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(message);
	if (!copied.isNull) result.errorMessage = copied.get;
}

private void failLower(ref LowerContext lower, ref PegLoadResult result, size_t offset, const(char)[] message) {
	lower.failed = true;
	setLoadError(result, offset, message);
}

private void copyFirstDiagnosticError(ref const ecrs.context.Context store, ecrs.registry.EntityId root, ref PegLoadResult result) @trusted {
	const list = parse.cst.diagnosticsOf(store, root);
	if (list.length > 0) {
		const info = ecrs.context.findComponent!(parse.cst.DiagnosticInfo)(store, list[0]);
		if (info !is null) {
			const message = fp.string.size(info.message) > 0 ? fp.string.slice(info.message) : "invalid PEG syntax";
			setLoadError(result, info.startByte, message);
			return;
		}
	}
	setLoadError(result, 0, "invalid PEG syntax");
}

private struct ParsedValue(T) {
	T value = T.init;
	bool ok = false;
}

private struct CollectedAttrArgs {
	AttrArgument[4] items;
	size_t count = 0;
	bool ok = false;
}

private struct DirectToken {
	const(char)[] text = null;
	size_t startByte = 0;
}

private ParsedValue!(parse.grammar.SemanticKind) parseSemanticKindName(const(char)[] value) {
	if (value == "none") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.none, true);
	if (value == "keyword") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.keyword, true);
	if (value == "identifier") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.identifier, true);
	if (value == "type") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.type, true);
	if (value == "function") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.function_, true);
	if (value == "number") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.number, true);
	if (value == "string") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.string_, true);
	if (value == "comment") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.comment, true);
	if (value == "operator") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.operator_, true);
	if (value == "punctuation") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.punctuation, true);
	if (value == "parameter") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.parameter, true);
	if (value == "variable") return ParsedValue!(parse.grammar.SemanticKind)(parse.grammar.SemanticKind.variable, true);
	return ParsedValue!(parse.grammar.SemanticKind).init;
}

private bool applyZeroArgAttribute(const(char)[] tag, ref RuleAttributes attributes) {
	if (tag == "trivia") {
		attributes.role = parse.grammar.RuleRole.trivia;
		attributes.hasRole = true;
	} else if (tag == "token") {
		attributes.role = parse.grammar.RuleRole.token;
		attributes.hasRole = true;
	} else if (tag == "inline") {
		attributes.role = parse.grammar.RuleRole.inlined;
		attributes.hasRole = true;
	} else if (tag == "symbol") {
		attributes.role = parse.grammar.RuleRole.symbol;
		attributes.hasRole = true;
	} else if (tag == "fold") {
		attributes.role = parse.grammar.RuleRole.foldable;
		attributes.hasRole = true;
	} else if (tag == "top") {
		attributes.topLevel = parse.grammar.TopLevelPolicy.topLevelItem;
		attributes.hasTopLevel = true;
	} else if (tag == "braces") {
		attributes.delimiter = parse.grammar.DelimiterKind.braces;
		attributes.hasDelimiter = true;
	} else if (tag == "parens") {
		attributes.delimiter = parse.grammar.DelimiterKind.parens;
		attributes.hasDelimiter = true;
	} else if (tag == "brackets") {
		attributes.delimiter = parse.grammar.DelimiterKind.brackets;
		attributes.hasDelimiter = true;
	} else {
		return false;
	}
	return true;
}

private ParsedValue!(parse.grammar.OperatorKind) parseFixityName(const(char)[] value) {
	if (value == "prefix") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.prefix, true);
	if (value == "postfix") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.postfix, true);
	if (value == "left") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.infixLeft, true);
	if (value == "right") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.infixRight, true);
	if (value == "nonassoc") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.infixNonAssoc, true);
	return ParsedValue!(parse.grammar.OperatorKind).init;
}

private bool isAsciiWordLiteral(const(char)[] text) {
	if (text.length == 0) return false;
	foreach (byteValue; text) {
		if (!fp.string.ascii.isLetter(byteValue) && byteValue != '_') return false;
	}
	return true;
}

private CollectedAttrArgs collectAttrArgs(ref LowerContext lower, ecrs.registry.EntityId argsEntity) @trusted {
	CollectedAttrArgs collected;
	foreach (child; parse.cst.childrenOf(*lower.store, argsEntity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.attrItem) continue;
		if (collected.count >= collected.items.length) return CollectedAttrArgs.init;
		AttrArgument item;
		immutable pairNode = findChildByRule(*lower.store, child, lower.ids.attrKeyValue);
		if (pairNode != ecrs.registry.invalidEntity) {
			item.key = directToken(lower, pairNode, lower.ids.attrKey).text;
			item.value = directToken(lower, pairNode, lower.ids.attrValue).text;
		} else {
			item.value = directToken(lower, child, lower.ids.attrValue).text;
		}
		collected.items[collected.count++] = item;
	}
	collected.ok = true;
	return collected;
}

private bool applyPrattAttribute(ref LowerContext lower, size_t offset, const(AttrArgument)[] arguments, ref RuleAttributes attributes, ref PegLoadResult result) {
	if (arguments.length == 0) {
		attributes.hasPratt = true;
		attributes.prattTriviaMode = parse.grammar.PrattTriviaMode.useGrammarTrivia;
		attributes.prattTriviaRuleName = null;
		return true;
	}
	if (arguments.length == 1 && arguments[0].key.length == 0 && arguments[0].value.length > 0) {
		attributes.hasPratt = true;
		attributes.prattTriviaMode = parse.grammar.PrattTriviaMode.explicit;
		attributes.prattTriviaRuleName = arguments[0].value == "none" ? null : arguments[0].value;
		return true;
	}
	failLower(lower, result, offset, "expected `@pratt`, `@pratt(triviaRule)`, or `@pratt(none)`");
	return false;
}

private bool applyExtendAttribute(ref LowerContext lower, size_t offset, const(AttrArgument)[] arguments, ref RuleAttributes attributes, ref PegLoadResult result) {
	if (arguments.length != 3 || arguments[0].key.length > 0 || arguments[1].key.length > 0) {
		failLower(lower, result, offset, "expected `@extend(targetRule, fixity, anchor)`");
		return false;
	}
	immutable parsedFixity = parseFixityName(arguments[1].value);
	if (!parsedFixity.ok) {
		failLower(lower, result, offset, "expected fixity (`left`, `right`, `nonassoc`, `prefix`, or `postfix`) in `@extend`");
		return false;
	}
	attributes.extendFixity = parsedFixity.value;
	if (arguments[2].key.length == 0) {
		if (arguments[2].value == "top") attributes.extendAnchor = parse.grammar.PrattAnchorKind.top;
		else if (arguments[2].value == "bottom") attributes.extendAnchor = parse.grammar.PrattAnchorKind.bottom;
		else {
			failLower(lower, result, offset, "expected `top`, `bottom`, `same: target`, `above: target`, or `below: target` in `@extend`");
			return false;
		}
		attributes.extendAnchorName = null;
	} else {
		if (arguments[2].key == "same") attributes.extendAnchor = parse.grammar.PrattAnchorKind.sameAs;
		else if (arguments[2].key == "above") attributes.extendAnchor = parse.grammar.PrattAnchorKind.above;
		else if (arguments[2].key == "below") attributes.extendAnchor = parse.grammar.PrattAnchorKind.below;
		else {
			failLower(lower, result, offset, "expected `same:`, `above:`, or `below:` anchor key in `@extend`");
			return false;
		}
		attributes.extendAnchorName = arguments[2].value;
	}
	attributes.extendTargetRule = arguments[0].value;
	attributes.hasExtend = true;
	return true;
}

private bool applyAttribute(ref LowerContext lower, ecrs.registry.EntityId attrEntity, ref RuleAttributes attributes, ref PegLoadResult result) @trusted {
	const(char)[] tag = directToken(lower, attrEntity, lower.ids.attrName).text;
	CollectedAttrArgs collected;
	collected.ok = true;
	immutable offset = parse.cst.spanOf(*lower.store, attrEntity).startByte;
	foreach (child; parse.cst.childrenOf(*lower.store, attrEntity)) {
		immutable childRule = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (childRule == lower.ids.attrArgs) {
			collected = collectAttrArgs(lower, child);
			if (!collected.ok) {
				failLower(lower, result, offset, "too many arguments in rule annotation");
				return false;
			}
		}
	}
	const arguments = collected.items[0 .. collected.count];
	if (tag == "semantic") {
		if (arguments.length != 1 || arguments[0].key.length > 0) {
			failLower(lower, result, offset, "expected valid `@semantic(kind)` annotation argument");
			return false;
		}
		immutable parsedKind = parseSemanticKindName(arguments[0].value);
		if (!parsedKind.ok) {
			failLower(lower, result, offset, "expected valid `@semantic(kind)` annotation argument");
			return false;
		}
		attributes.semanticKind = parsedKind.value;
		attributes.hasSemantic = true;
		return true;
	}
	if (tag == "action") {
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].value.length == 0) {
			failLower(lower, result, offset, "expected `@action(name)` annotation argument");
			return false;
		}
		attributes.actionName = arguments[0].value;
		attributes.hasAction = true;
		return true;
	}
	if (tag == "pratt") return applyPrattAttribute(lower, offset, arguments, attributes, result);
	if (tag == "extend") return applyExtendAttribute(lower, offset, arguments, attributes, result);
	if (tag == "fixit") {
		failLower(lower, result, offset, "`@fixit` requires a `{ ... }` body and stands alone rather than annotating a rule");
		return false;
	}
	if (arguments.length > 0) {
		failLower(lower, result, offset, "unexpected argument on zero-argument rule annotation");
		return false;
	}
	if (!applyZeroArgAttribute(tag, attributes)) {
		failLower(lower, result, offset, "unknown rule annotation");
		return false;
	}
	return true;
}

private bool applyRuleMetadata(ref LowerContext lower, parse.grammar.RuleId ruleId, ref const RuleAttributes attributes, ecrs.registry.EntityId entity, ecrs.registry.EntityId actionBlockEntity, ref PegLoadResult result) @trusted {
	if (attributes.hasRole) {
		parse.grammar.setRuleRole(*lower.target, ruleId, attributes.role);
		if (attributes.role == parse.grammar.RuleRole.trivia && lower.target.triviaRule == parse.grammar.invalidRule)
			parse.grammar.setTriviaRule(*lower.target, ruleId);
	}
	if (attributes.hasSemantic) parse.grammar.setRuleSemantic(*lower.target, ruleId, attributes.semanticKind);
	if (attributes.hasDelimiter) parse.grammar.setRuleDelimiter(*lower.target, ruleId, attributes.delimiter);
	if (attributes.hasTopLevel) parse.grammar.setRuleTopLevel(*lower.target, ruleId, attributes.topLevel);
	if (actionBlockEntity != ecrs.registry.invalidEntity) {
		immutable bodyNode = findChildByRule(*lower.store, actionBlockEntity, lower.ids.actionBody);
		const actionText = bodyNode != ecrs.registry.invalidEntity ? parse.cst.textOf(*lower.store, lower.root, bodyNode) : "";
		if (!parse.grammar.setRuleInlineAction(*lower.target, ruleId, actionText, attributes.hasAction ? attributes.actionName : null)) {
			failLower(lower, result, parse.cst.spanOf(*lower.store, actionBlockEntity).startByte, "allocation refused while storing inline action");
			return false;
		}
	} else if (attributes.hasAction) {
		if (!parse.grammar.setRuleAction(*lower.target, ruleId, attributes.actionName)) {
			failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "allocation refused while storing action name");
			return false;
		}
	}
	return true;
}

private bool registerPrattOpFromExpr(ref LowerContext lower, parse.grammar.RuleId targetRule, parse.grammar.RuleId resultRuleId, parse.grammar.ExprId opExpr, parse.grammar.OperatorKind fixity, parse.grammar.PrattAnchorKind anchor, uint tierIndex, const(char)[] anchorName, size_t offset, ref PegLoadResult result) @trusted {
	const node = lower.target.expressions[opExpr];
	bool added = false;
	if (node.kind == parse.grammar.ExprKind.literal) {
		const litText = fp.string.slice(lower.target.literals[node.first]);
		immutable boundary = isAsciiWordLiteral(litText) ? parse.grammar.WordBoundaryMode.requireBoundary : parse.grammar.WordBoundaryMode.none;
		added = parse.grammar.addPrattRuleLiteralOp(*lower.target, targetRule, litText, fixity, resultRuleId, anchor, tierIndex, anchorName, boundary);
	} else {
		added = parse.grammar.addPrattRuleExprOp(*lower.target, targetRule, opExpr, fixity, resultRuleId, anchor, tierIndex, anchorName);
	}
	if (!added) failLower(lower, result, offset, "allocation refused while registering Pratt operator");
	return added;
}

private parse.grammar.RuleId resolvePrattAtomRule(ref LowerContext lower, const(char)[] ruleName, parse.grammar.ExprId atomExpr, size_t offset, ref PegLoadResult result) @trusted {
	if (lower.target.expressions[atomExpr].kind == parse.grammar.ExprKind.ruleRef)
		return lower.target.expressions[atomExpr].first;
	fp.string.String synthName;
	scope(exit) fp.string.free(synthName);
	if (!fp.string.append(synthName, ruleName) || !fp.string.append(synthName, "__atom")) {
		failLower(lower, result, offset, "allocation refused while creating synthetic Pratt atom rule");
		return parse.grammar.invalidRule;
	}
	immutable atomRule = parse.grammar.addRule(*lower.target, fp.string.slice(synthName));
	if (atomRule == parse.grammar.invalidRule) {
		failLower(lower, result, offset, "allocation refused while creating synthetic Pratt atom rule");
		return parse.grammar.invalidRule;
	}
	parse.grammar.setRuleBody(*lower.target, atomRule, atomExpr);
	return atomRule;
}

private bool lowerPrattArm(ref LowerContext lower, parse.grammar.RuleId ownerRule, parse.grammar.PrattId prattId, ecrs.registry.EntityId armEntity, ref uint currentTier, ref PegLoadResult result) @trusted {
	RuleAttributes armAttrs;
	const(char)[] fixityText = directToken(lower, armEntity, lower.ids.fixity).text;
	const(char)[] armName = directToken(lower, armEntity, lower.ids.ident).text;
	ecrs.registry.EntityId choiceEntity = ecrs.registry.invalidEntity;
	ecrs.registry.EntityId actionBlockEntity = ecrs.registry.invalidEntity;
	immutable offset = parse.cst.spanOf(*lower.store, armEntity).startByte;
	foreach (child; parse.cst.childrenOf(*lower.store, armEntity)) {
		immutable childRule = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (childRule == lower.ids.attribute) {
			if (!applyAttribute(lower, child, armAttrs, result)) return false;
		} else if (childRule == lower.ids.choice) {
			choiceEntity = child;
		} else if (childRule == lower.ids.actionBlock) {
			actionBlockEntity = child;
		}
	}
	if (armAttrs.hasPratt || armAttrs.hasExtend) {
		failLower(lower, result, offset, "`@pratt` and `@extend` cannot be applied to an inline Pratt arm");
		return false;
	}
	immutable parsedFixity = parseFixityName(fixityText);
	if (armName.length == 0 || choiceEntity == ecrs.registry.invalidEntity || !parsedFixity.ok) {
		failLower(lower, result, offset, "malformed Pratt operator arm");
		return false;
	}
	if (currentTier == uint.max) {
		currentTier = parse.grammar.addPrattTier(*lower.target, prattId, null);
		if (currentTier == uint.max) {
			failLower(lower, result, offset, "allocation refused while creating implicit Pratt tier");
			return false;
		}
	}
	immutable armRuleId = parse.grammar.addRule(*lower.target, armName);
	if (armRuleId == parse.grammar.invalidRule) {
		failLower(lower, result, offset, "allocation refused while creating Pratt arm rule");
		return false;
	}
	if (!applyRuleMetadata(lower, armRuleId, armAttrs, armEntity, actionBlockEntity, result)) return false;
	immutable opExpr = lowerChoice(lower, choiceEntity, result, 0);
	if (lower.failed || opExpr == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(*lower.target, armRuleId, opExpr);
	return registerPrattOpFromExpr(lower, ownerRule, armRuleId, opExpr, parsedFixity.value, parse.grammar.PrattAnchorKind.inlineTier, currentTier, null, offset, result);
}

private bool lowerPrattRule(ref LowerContext lower, parse.grammar.RuleId ruleId, const(char)[] ruleName, ref const RuleAttributes attributes, ecrs.registry.EntityId ruleEntity, parse.grammar.ExprId atomExpr, ref PegLoadResult result) @trusted {
	immutable offset = parse.cst.spanOf(*lower.store, ruleEntity).startByte;
	immutable atomRule = resolvePrattAtomRule(lower, ruleName, atomExpr, offset, result);
	if (atomRule == parse.grammar.invalidRule) return false;
	parse.grammar.RuleId triviaRule = parse.grammar.invalidRule;
	if (attributes.prattTriviaMode == parse.grammar.PrattTriviaMode.explicit && attributes.prattTriviaRuleName.length > 0) {
		triviaRule = parse.grammar.addRule(*lower.target, attributes.prattTriviaRuleName);
		if (triviaRule == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "allocation refused while resolving Pratt trivia rule");
			return false;
		}
	}
	immutable prattId = parse.grammar.addPrattSpec(*lower.target, atomRule, triviaRule, ruleId, attributes.prattTriviaMode);
	if (prattId == parse.grammar.invalidPratt) {
		failLower(lower, result, offset, "allocation refused while creating Pratt specification");
		return false;
	}
	immutable prattExpr = parse.grammar.exprPratt(*lower.target, prattId);
	if (prattExpr == parse.grammar.invalidExpr) {
		failLower(lower, result, offset, "allocation refused while creating Pratt expression");
		return false;
	}
	parse.grammar.setRuleBody(*lower.target, ruleId, prattExpr);

	uint currentTier = uint.max;
	foreach (child; parse.cst.childrenOf(*lower.store, ruleEntity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.prattItem) continue;
		immutable tierEntity = findChildByRule(*lower.store, child, lower.ids.prattTier);
		if (tierEntity != ecrs.registry.invalidEntity) {
			const tierNameText = directToken(lower, tierEntity, lower.ids.tierName).text;
			currentTier = parse.grammar.addPrattTier(*lower.target, prattId, tierNameText);
			if (currentTier == uint.max) {
				failLower(lower, result, parse.cst.spanOf(*lower.store, tierEntity).startByte, "allocation refused while adding Pratt tier");
				return false;
			}
			continue;
		}
		immutable armEntity = findChildByRule(*lower.store, child, lower.ids.prattArm);
		if (armEntity != ecrs.registry.invalidEntity) {
			if (!lowerPrattArm(lower, ruleId, prattId, armEntity, currentTier, result)) return false;
		}
	}
	return true;
}

private struct PendingFixit {
	fp.string.String code;
	fp.string.String badTemplate;
	fp.string.String goodTemplate;
	fp.string.String message;
	fp.string.String fixTitle;
	fp.dynarray.DynamicArray!(parse.grammar.MetaSample) samples;
	parse.grammar.FixitTier tier = parse.grammar.FixitTier.automatic;
	bool hasCode = false;
	bool hasBad = false;
	bool hasGood = false;
	bool hasMessage = false;
	bool hasTitle = false;
	bool hasTier = false;
}

private ParsedValue!(parse.grammar.FixitTier) parseFixitTierName(const(char)[] value) {
	if (value == "auto" || value == "automatic") return ParsedValue!(parse.grammar.FixitTier)(parse.grammar.FixitTier.automatic, true);
	if (value == "fingerprint") return ParsedValue!(parse.grammar.FixitTier)(parse.grammar.FixitTier.fingerprint, true);
	if (value == "errorProduction") return ParsedValue!(parse.grammar.FixitTier)(parse.grammar.FixitTier.errorProduction, true);
	return ParsedValue!(parse.grammar.FixitTier).init;
}

private struct FixitValueResult {
	bool ok = false;
	bool wasString = false;
}

private FixitValueResult lowerFixitValue(ref LowerContext lower, ecrs.registry.EntityId valueEntity, ref fp.string.String output, ref PegLoadResult result) @trusted {
	const rawToken = directToken(lower, valueEntity, lower.ids.stringLit);
	if (rawToken.text.length > 0) {
		immutable ok = decodeStringLiteral(lower, rawToken.text, rawToken.startByte, output, result);
		return FixitValueResult(ok, true);
	}
	const bareToken = directToken(lower, valueEntity, lower.ids.attrValue);
	if (bareToken.text.length == 0) {
		failLower(lower, result, parse.cst.spanOf(*lower.store, valueEntity).startByte, "missing value in `@fixit` field");
		return FixitValueResult.init;
	}
	if (!fp.string.append(output, bareToken.text)) {
		failLower(lower, result, bareToken.startByte, "allocation refused");
		return FixitValueResult.init;
	}
	return FixitValueResult(true, false);
}

private bool assignFixitStringField(ref LowerContext lower, size_t offset, bool wasString, ref fp.string.String decoded, ref fp.string.String target, ref bool present, bool allowEmpty, ref PegLoadResult result) {
	if (!wasString) {
		failLower(lower, result, offset, "expected quoted string literal in `@fixit` field");
		return false;
	}
	if (present) {
		failLower(lower, result, offset, "duplicate field in `@fixit` block");
		return false;
	}
	if (!allowEmpty && fp.string.size(decoded) == 0) {
		failLower(lower, result, offset, "`@fixit` string field must not be empty");
		return false;
	}
	target = decoded;
	decoded = fp.string.String.init;
	present = true;
	return true;
}

private bool lowerFixitSampleField(ref LowerContext lower, ecrs.registry.EntityId sampleFieldEntity, ref PendingFixit pending, ref PegLoadResult result) @trusted {
	foreach (child; parse.cst.childrenOf(*lower.store, sampleFieldEntity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.fixitSample) continue;
		const nameToken = directToken(lower, child, lower.ids.ident);
		const sampleToken = directToken(lower, child, lower.ids.stringLit);
		if (nameToken.text.length == 0 || sampleToken.text.length < 2) {
			failLower(lower, result, parse.cst.spanOf(*lower.store, child).startByte, "malformed `sample:` binding in `@fixit`");
			return false;
		}
		parse.grammar.MetaSample entry;
		if (!fp.string.append(entry.name, nameToken.text) || !decodeStringLiteral(lower, sampleToken.text, sampleToken.startByte, entry.sampleText, result)) {
			fp.lifecycle.endLifetime(entry);
			if (!lower.failed) failLower(lower, result, nameToken.startByte, "allocation refused while storing `@fixit` sample");
			return false;
		}
		if (!fp.dynarray.pushBack(pending.samples, entry)) {
			failLower(lower, result, nameToken.startByte, "allocation refused while storing `@fixit` sample");
			return false;
		}
	}
	return true;
}

private bool lowerFixitKeyValue(ref LowerContext lower, ecrs.registry.EntityId pairEntity, ref PendingFixit pending, ref PegLoadResult result) @trusted {
	const keyToken = directToken(lower, pairEntity, lower.ids.fixitKey);
	const fieldKey = keyToken.text;
	immutable keyOffset = keyToken.startByte;
	immutable valueEntity = findChildByRule(*lower.store, pairEntity, lower.ids.fixitValue);
	if (fieldKey.length == 0 || valueEntity == ecrs.registry.invalidEntity) {
		failLower(lower, result, parse.cst.spanOf(*lower.store, pairEntity).startByte, "malformed field in `@fixit` block");
		return false;
	}
	if (fieldKey == "sample") {
		failLower(lower, result, keyOffset, "expected `sample: name = \"text\"` binding in `@fixit`");
		return false;
	}
	fp.string.String decoded;
	scope(exit) fp.string.free(decoded);
	immutable valueResult = lowerFixitValue(lower, valueEntity, decoded, result);
	if (!valueResult.ok) return false;

	if (fieldKey == "bad")
		return assignFixitStringField(lower, keyOffset, valueResult.wasString, decoded, pending.badTemplate, pending.hasBad, false, result);
	if (fieldKey == "good")
		return assignFixitStringField(lower, keyOffset, valueResult.wasString, decoded, pending.goodTemplate, pending.hasGood, true, result);
	if (fieldKey == "message")
		return assignFixitStringField(lower, keyOffset, valueResult.wasString, decoded, pending.message, pending.hasMessage, false, result);
	if (fieldKey == "title")
		return assignFixitStringField(lower, keyOffset, valueResult.wasString, decoded, pending.fixTitle, pending.hasTitle, true, result);
	if (fieldKey == "code") {
		if (pending.hasCode) {
			failLower(lower, result, keyOffset, "duplicate `code` in `@fixit` block");
			return false;
		}
		pending.code = decoded;
		decoded = fp.string.String.init;
		pending.hasCode = true;
		return true;
	}
	if (fieldKey == "tier") {
		if (pending.hasTier) {
			failLower(lower, result, keyOffset, "duplicate `tier` in `@fixit` block");
			return false;
		}
		immutable parsedTier = parseFixitTierName(fp.string.slice(decoded));
		if (valueResult.wasString || !parsedTier.ok) {
			failLower(lower, result, keyOffset, "expected `auto`, `automatic`, `fingerprint`, or `errorProduction` for `@fixit` tier");
			return false;
		}
		pending.tier = parsedTier.value;
		pending.hasTier = true;
		return true;
	}
	failLower(lower, result, keyOffset, "unknown field in `@fixit` block (expected `bad`, `good`, `message`, `title`, `sample`, `code`, or `tier`)");
	return false;
}

private bool lowerFixitDef(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	PendingFixit pending;
	scope(exit) fp.lifecycle.endLifetime(pending);
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;

	immutable headerEntity = findChildByRule(*lower.store, entity, lower.ids.fixitHeader);
	if (headerEntity != ecrs.registry.invalidEntity) {
		immutable valueEntity = findChildByRule(*lower.store, headerEntity, lower.ids.fixitValue);
		if (valueEntity == ecrs.registry.invalidEntity || !lowerFixitValue(lower, valueEntity, pending.code, result).ok)
			return false;
		pending.hasCode = true;
	}
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.fixitField) continue;
		immutable sampleField = findChildByRule(*lower.store, child, lower.ids.fixitSampleField);
		if (sampleField != ecrs.registry.invalidEntity) {
			if (!lowerFixitSampleField(lower, sampleField, pending, result)) return false;
			continue;
		}
		immutable pairEntity = findChildByRule(*lower.store, child, lower.ids.fixitKeyValue);
		if (pairEntity != ecrs.registry.invalidEntity) {
			if (!lowerFixitKeyValue(lower, pairEntity, pending, result)) return false;
		}
	}
	if (!pending.hasBad) {
		failLower(lower, result, offset, "missing `bad` field in `@fixit` block");
		return false;
	}
	if (!pending.hasGood) {
		failLower(lower, result, offset, "missing `good` field in `@fixit` block");
		return false;
	}
	if (!pending.hasMessage) {
		failLower(lower, result, offset, "missing `message` field in `@fixit` block");
		return false;
	}
	const titleText = pending.hasTitle ? fp.string.slice(pending.fixTitle) : fp.string.slice(pending.message);
	immutable exampleIndex = parse.grammar.addFixitExample(lower.target.fixits, fp.string.slice(pending.code), fp.string.slice(pending.message), titleText, fp.string.slice(pending.badTemplate), fp.string.slice(pending.goodTemplate), pending.tier);
	if (exampleIndex == fp.pointer.notFound) {
		failLower(lower, result, offset, "allocation refused while storing `@fixit` declaration");
		return false;
	}
	foreach (i; 0 .. fp.dynarray.size(pending.samples)) {
		if (!parse.grammar.addFixitSample(lower.target.fixits, exampleIndex, fp.string.slice(pending.samples[i].name), fp.string.slice(pending.samples[i].sampleText))) {
			cast(void) fp.dynarray.resize(lower.target.fixits.examples, exampleIndex);
			failLower(lower, result, offset, "allocation refused while storing `@fixit` sample");
			return false;
		}
	}
	return true;
}

private bool lowerRuleDef(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	RuleAttributes attributes;
	const(char)[] ruleName = directToken(lower, entity, lower.ids.ident).text;
	ecrs.registry.EntityId choiceEntity = ecrs.registry.invalidEntity;
	ecrs.registry.EntityId actionBlockEntity = ecrs.registry.invalidEntity;
	bool hasPrattItems = false;
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		immutable childRule = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (childRule == lower.ids.attribute) {
			if (!applyAttribute(lower, child, attributes, result)) return false;
		} else if (childRule == lower.ids.choice) {
			choiceEntity = child;
		} else if (childRule == lower.ids.actionBlock) {
			actionBlockEntity = child;
		} else if (childRule == lower.ids.prattItem) {
			hasPrattItems = true;
		}
	}
	if (ruleName.length == 0 || choiceEntity == ecrs.registry.invalidEntity) {
		failLower(lower, result, offset, "malformed rule definition");
		return false;
	}
	if (attributes.hasPratt && attributes.hasExtend) {
		failLower(lower, result, offset, "`@pratt` and `@extend` cannot be combined on the same rule");
		return false;
	}
	if (hasPrattItems && !attributes.hasPratt) {
		failLower(lower, result, offset, "Pratt operator arms require `@pratt` annotation on the rule");
		return false;
	}
	immutable ruleId = parse.grammar.addRule(*lower.target, ruleName);
	if (ruleId == parse.grammar.invalidRule) {
		failLower(lower, result, offset, "allocation refused while creating rule");
		return false;
	}
	if (lower.target.startRule == parse.grammar.invalidRule)
		parse.grammar.setStartRule(*lower.target, ruleId);
	if (!applyRuleMetadata(lower, ruleId, attributes, entity, actionBlockEntity, result)) return false;

	immutable bodyExpr = lowerChoice(lower, choiceEntity, result, 0);
	if (lower.failed || bodyExpr == parse.grammar.invalidExpr) return false;
	if (attributes.hasPratt)
		return lowerPrattRule(lower, ruleId, ruleName, attributes, entity, bodyExpr, result);

	parse.grammar.setRuleBody(*lower.target, ruleId, bodyExpr);
	if (attributes.hasExtend) {
		immutable targetRule = parse.grammar.addRule(*lower.target, attributes.extendTargetRule);
		if (targetRule == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "allocation refused while resolving `@extend` target rule");
			return false;
		}
		return registerPrattOpFromExpr(lower, targetRule, ruleId, bodyExpr, attributes.extendFixity, attributes.extendAnchor, uint.max, attributes.extendAnchorName, offset, result);
	}
	return true;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerChoice(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	if (depth >= maxPegDepth) {
		failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "PEG expression nesting exceeds limit");
		return parse.grammar.invalidExpr;
	}
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) alternatives;
	scope(exit) fp.dynarray.free(alternatives);
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.sequence) continue;
		immutable branch = lowerSequence(lower, child, result, depth + 1);
		if (lower.failed || branch == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		if (!fp.dynarray.pushBack(alternatives, branch)) {
			failLower(lower, result, 0, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	if (fp.dynarray.size(alternatives) == 0) {
		immutable emptyId = parse.grammar.exprEmpty(*lower.target);
		if (emptyId == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
		return emptyId;
	}
	immutable created = parse.grammar.exprChoice(*lower.target, fp.dynarray.slice(alternatives));
	if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
	return created;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerSequence(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) items;
	scope(exit) fp.dynarray.free(items);
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.prefix) continue;
		immutable item = lowerPrefix(lower, child, result, depth + 1);
		if (lower.failed || item == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		if (!fp.dynarray.pushBack(items, item)) {
			failLower(lower, result, 0, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	immutable created = parse.grammar.exprSequence(*lower.target, fp.dynarray.slice(items));
	if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
	return created;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerPrefix(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	if (depth >= maxPegDepth) {
		failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "PEG expression nesting exceeds limit");
		return parse.grammar.invalidExpr;
	}
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		immutable ruleId = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (ruleId == lower.ids.andPred || ruleId == lower.ids.notPred) {
			immutable innerEntity = findChildByRule(*lower.store, child, lower.ids.prefix);
			immutable inner = lowerPrefix(lower, innerEntity, result, depth + 1);
			if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
			immutable created = ruleId == lower.ids.andPred ? parse.grammar.exprAnd(*lower.target, inner) : parse.grammar.exprNot(*lower.target, inner);
			if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return created;
		}
		if (ruleId == lower.ids.cutExpr) return lowerCut(lower, child, result);
		if (ruleId == lower.ids.postfix) return lowerPostfix(lower, child, result, depth + 1);
	}
	failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "empty prefix node");
	return parse.grammar.invalidExpr;
}

private parse.grammar.ExprId lowerCut(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	parse.grammar.LabelId label = parse.grammar.invalidLabel;
	const labelText = directToken(lower, entity, lower.ids.labelName).text;
	if (labelText.length > 0) {
		label = parse.grammar.internLabel(*lower.target, labelText);
		if (label == parse.grammar.invalidLabel) {
			failLower(lower, result, 0, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	immutable created = parse.grammar.exprCut(*lower.target, label);
	if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
	return created;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerPostfix(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	immutable primaryEntity = findChildByRule(*lower.store, entity, lower.ids.primary);
	auto current = lowerPrimary(lower, primaryEntity, result, depth + 1);
	if (lower.failed || current == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;

	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.postfixOp) continue;
		const opKids = parse.cst.childrenOf(*lower.store, child);
		if (opKids.length == 0) continue;
		immutable opEntity = opKids[0];
		immutable opRule = parse.cst.syntaxNodeOf(*lower.store, opEntity).ruleId;
		if (opRule == lower.ids.starOp) current = parse.grammar.exprZeroOrMore(*lower.target, current);
		else if (opRule == lower.ids.plusOp) current = parse.grammar.exprOneOrMore(*lower.target, current);
		else if (opRule == lower.ids.optOp) current = parse.grammar.exprOptional(*lower.target, current);
		else if (opRule == lower.ids.recoverOp) current = lowerRecover(lower, opEntity, current, result, depth + 1);
		if (lower.failed || current == parse.grammar.invalidExpr) {
			failLower(lower, result, 0, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	return current;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerRecover(ref LowerContext lower, ecrs.registry.EntityId entity, parse.grammar.ExprId bodyExpr, ref PegLoadResult result, size_t depth) @trusted {
	parse.grammar.LabelId label = parse.grammar.invalidLabel;
	const labelText = directToken(lower, entity, lower.ids.labelName).text;
	if (labelText.length > 0) {
		label = parse.grammar.internLabel(*lower.target, labelText);
		if (label == parse.grammar.invalidLabel) {
			failLower(lower, result, 0, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	parse.grammar.ExprId recovery = parse.grammar.invalidExpr;
	immutable bodyEntity = findChildByRule(*lower.store, entity, lower.ids.recoverBody);
	if (bodyEntity != ecrs.registry.invalidEntity) {
		immutable choiceEntity = findChildByRule(*lower.store, bodyEntity, lower.ids.choice);
		recovery = lowerChoice(lower, choiceEntity, result, depth + 1);
	} else {
		recovery = parse.grammar.exprEmpty(*lower.target);
	}
	if (lower.failed || recovery == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	return parse.grammar.exprRecover(*lower.target, bodyExpr, label, recovery);
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerPrimary(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		immutable ruleId = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (ruleId == lower.ids.group) {
			immutable choiceEntity = findChildByRule(*lower.store, child, lower.ids.choice);
			return lowerChoice(lower, choiceEntity, result, depth + 1);
		}
		if (ruleId == lower.ids.anyDot) {
			immutable anyId = parse.grammar.exprAnyChar(*lower.target);
			if (anyId == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return anyId;
		}
		if (ruleId == lower.ids.stringTerm) {
			const raw = directToken(lower, child, lower.ids.stringLit);
			return lowerStringLiteral(lower, raw.text, raw.startByte, result);
		}
		if (ruleId == lower.ids.classTerm) {
			const raw = directToken(lower, child, lower.ids.charClass);
			return lowerCharClass(lower, raw.text, raw.startByte, result);
		}
		if (ruleId == lower.ids.unicodeTerm) {
			const raw = directToken(lower, child, lower.ids.unicodeClass);
			return lowerUnicodeClass(lower, raw.text, raw.startByte, result);
		}
		if (ruleId == lower.ids.ruleRef) {
			const ruleName = directToken(lower, child, lower.ids.ident).text;
			immutable refRuleId = parse.grammar.addRule(*lower.target, ruleName);
			if (refRuleId == parse.grammar.invalidRule) {
				failLower(lower, result, 0, "allocation refused");
				return parse.grammar.invalidExpr;
			}
			immutable created = parse.grammar.exprRuleRef(*lower.target, refRuleId);
			if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return created;
		}
	}
	failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "unexpected primary node");
	return parse.grammar.invalidExpr;
}

private DirectToken directToken(ref const LowerContext lower, ecrs.registry.EntityId parent, parse.grammar.RuleId ruleId) @trusted {
	immutable tokenIndex = parse.cst.findDirectTokenByRule(*lower.store, lower.root, parent, ruleId);
	if (tokenIndex != fp.pointer.notFound) {
		immutable entry = parse.cst.documentTokensOf(*lower.store, lower.root)[tokenIndex];
		return DirectToken(parse.cst.tokenTextOf(*lower.store, lower.root, entry), entry.startByte);
	}
	immutable child = findChildByRule(*lower.store, parent, ruleId);
	if (child != ecrs.registry.invalidEntity)
		return DirectToken(parse.cst.textOf(*lower.store, lower.root, child), parse.cst.spanOf(*lower.store, child).startByte);
	return DirectToken.init;
}

private ecrs.registry.EntityId findChildByRule(ref const ecrs.context.Context store, ecrs.registry.EntityId parent, parse.grammar.RuleId ruleId) {
	foreach (child; parse.cst.childrenOf(store, parent)) {
		if (parse.cst.syntaxNodeOf(store, child).ruleId == ruleId) return child;
	}
	return ecrs.registry.invalidEntity;
}

private ParsedValue!uint decodeHexSlice(const(char)[] slice, ref size_t cursor, size_t count) {
	if (cursor + count > slice.length) return ParsedValue!uint.init;
	uint value = 0;
	foreach (i; 0 .. count) {
		immutable digit = slice[cursor++];
		if (digit >= '0' && digit <= '9') value = (value << 4) | cast(uint)(digit - '0');
		else if (digit >= 'a' && digit <= 'f') value = (value << 4) | cast(uint)(10 + digit - 'a');
		else if (digit >= 'A' && digit <= 'F') value = (value << 4) | cast(uint)(10 + digit - 'A');
		else return ParsedValue!uint.init;
	}
	return ParsedValue!uint(value, true);
}

private ParsedValue!uint readEscapedUnit(const(char)[] slice, ref size_t cursor) {
	if (cursor >= slice.length) return ParsedValue!uint.init;
	immutable escaped = slice[cursor++];
	switch (escaped) {
		case 'n':
			return ParsedValue!uint('\n', true);
		case 'r':
			return ParsedValue!uint('\r', true);
		case 't':
			return ParsedValue!uint('\t', true);
		case 'v':
			return ParsedValue!uint('\v', true);
		case 'f':
			return ParsedValue!uint('\f', true);
		case 'a':
			return ParsedValue!uint('\a', true);
		case 'b':
			return ParsedValue!uint('\b', true);
		case '\\':
			return ParsedValue!uint('\\', true);
		case '\'':
			return ParsedValue!uint('\'', true);
		case '"':
			return ParsedValue!uint('"', true);
		case '-':
			return ParsedValue!uint('-', true);
		case ']':
			return ParsedValue!uint(']', true);
		case '[':
			return ParsedValue!uint('[', true);
		case 'x':
			return decodeHexSlice(slice, cursor, 2);
		case 'u':
			return decodeHexSlice(slice, cursor, 4);
		case 'U':
			return decodeHexSlice(slice, cursor, 8);
		default:
			return ParsedValue!uint(cast(uint) escaped, true);
	}
}

private bool decodeStringLiteral(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref fp.string.String literal, ref PegLoadResult result) @trusted {
	if (raw.length < 2) {
		failLower(lower, result, baseOffset, "unterminated string literal");
		return false;
	}
	const inner = raw[1 .. $ - 1];
	size_t cursor = 0;
	while (cursor < inner.length) {
		uint codepoint = 0;
		if (inner[cursor] == '\\') {
			++cursor;
			immutable escaped = readEscapedUnit(inner, cursor);
			if (!escaped.ok) {
				failLower(lower, result, baseOffset + 1 + cursor, "invalid escape in PEG string literal");
				return false;
			}
			codepoint = escaped.value;
		} else {
			immutable decoded = fp.string.utf.decode(inner, cursor);
			codepoint = decoded.valid ? decoded.codepoint : fp.string.utf.replacementCharacter;
		}
		if (fp.string.utf.append(literal, codepoint) != fp.string.utf.EncodeError.none) {
			failLower(lower, result, baseOffset, "allocation refused");
			return false;
		}
	}
	return true;
}

private parse.grammar.ExprId lowerStringLiteral(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref PegLoadResult result) @trusted {
	fp.string.String literal;
	scope(exit) fp.string.free(literal);
	if (!decodeStringLiteral(lower, raw, baseOffset, literal, result))
		return parse.grammar.invalidExpr;
	immutable created = parse.grammar.exprLiteral(*lower.target, fp.string.slice(literal));
	if (created == parse.grammar.invalidExpr) failLower(lower, result, baseOffset, "allocation refused");
	return created;
}

private ParsedValue!uint readClassUnit(const(char)[] inner, ref size_t cursor) {
	if (inner[cursor] == '\\') {
		++cursor;
		return readEscapedUnit(inner, cursor);
	}
	immutable decoded = fp.string.utf.decode(inner, cursor);
	return ParsedValue!uint(decoded.valid ? decoded.codepoint : fp.string.utf.replacementCharacter, true);
}

private struct ParsedUnicodeEscape {
	fp.string.unicode.UnicodeProperty property = fp.string.unicode.UnicodeProperty.none;
	string errorText = null;
	bool negated = false;
	bool ok = false;
}

private ParsedUnicodeEscape parseUnicodeEscape(const(char)[] slice, ref size_t cursor) {
	ParsedUnicodeEscape result;
	if (cursor + 4 > slice.length || slice[cursor] != '\\') {
		result.errorText = "malformed Unicode property escape";
		return result;
	}
	immutable kind = slice[cursor + 1];
	if (kind != 'p' && kind != 'P') {
		result.errorText = "malformed Unicode property escape";
		return result;
	}
	if (slice[cursor + 2] != '{') {
		result.errorText = "expected `{` after `\\p` or `\\P`";
		return result;
	}
	size_t closeIndex = cursor + 3;
	while (closeIndex < slice.length && slice[closeIndex] != '}') ++closeIndex;
	if (closeIndex >= slice.length) {
		result.errorText = "unterminated Unicode property escape `\\p{...}`";
		return result;
	}
	immutable property = fp.string.unicode.propertyByName(slice[cursor + 3 .. closeIndex]);
	if (property == fp.string.unicode.UnicodeProperty.none) {
		result.errorText = "unknown Unicode property name in `\\p{...}`";
		return result;
	}
	result.property = property;
	result.negated = kind == 'P';
	result.ok = true;
	cursor = closeIndex + 1;
	return result;
}

private parse.grammar.ExprId lowerUnicodeClass(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref PegLoadResult result) @trusted {
	size_t cursor = 0;
	immutable parsed = parseUnicodeEscape(raw, cursor);
	if (!parsed.ok || cursor != raw.length) {
		failLower(lower, result, baseOffset, parsed.errorText.length > 0 ? parsed.errorText : "malformed Unicode property class");
		return parse.grammar.invalidExpr;
	}
	immutable negation = parsed.negated ? parse.grammar.NegationMode.negated : parse.grammar.NegationMode.positive;
	immutable created = parse.grammar.exprCharClass(*lower.target, null, negation, parsed.property, 0);
	if (created == parse.grammar.invalidExpr) failLower(lower, result, baseOffset, "allocation refused");
	return created;
}

private parse.grammar.ExprId lowerCharClass(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref PegLoadResult result) @trusted {
	if (raw.length < 2) {
		failLower(lower, result, baseOffset, "unterminated character class");
		return parse.grammar.invalidExpr;
	}
	const(char)[] inner = raw[1 .. $ - 1];
	parse.grammar.NegationMode negation = parse.grammar.NegationMode.positive;
	if (inner.length > 0 && inner[0] == '^') {
		negation = parse.grammar.NegationMode.negated;
		inner = inner[1 .. $];
	}
	fp.dynarray.DynamicArray!(uint[2]) ranges;
	scope(exit) fp.dynarray.free(ranges);
	ushort unicodePosMask = 0;
	ushort unicodeNegMask = 0;
	size_t cursor = 0;
	while (cursor < inner.length) {
		if (cursor + 1 < inner.length && inner[cursor] == '\\' && (inner[cursor + 1] == 'p' || inner[cursor + 1] == 'P')) {
			immutable parsed = parseUnicodeEscape(inner, cursor);
			if (!parsed.ok) {
				failLower(lower, result, baseOffset + cursor, parsed.errorText);
				return parse.grammar.invalidExpr;
			}
			if (parsed.negated) unicodeNegMask |= parsed.property;
			else unicodePosMask |= parsed.property;
			continue;
		}
		immutable lowUnit = readClassUnit(inner, cursor);
		if (!lowUnit.ok) {
			failLower(lower, result, baseOffset + cursor, "invalid escape in PEG character class");
			return parse.grammar.invalidExpr;
		}
		immutable low = lowUnit.value;
		uint high = low;
		if (cursor + 1 < inner.length && inner[cursor] == '-') {
			++cursor;
			immutable highUnit = readClassUnit(inner, cursor);
			if (!highUnit.ok) {
				failLower(lower, result, baseOffset + cursor, "invalid range end in PEG character class");
				return parse.grammar.invalidExpr;
			}
			high = highUnit.value;
			if (high < low) {
				failLower(lower, result, baseOffset + cursor, "reversed range in PEG character class");
				return parse.grammar.invalidExpr;
			}
		}
		if (!fp.dynarray.pushBack(ranges, [low, high])) {
			failLower(lower, result, baseOffset, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	if (fp.dynarray.size(ranges) > parse.grammar.maxCharClassRanges) {
		failLower(lower, result, baseOffset, "character class exceeds range limit");
		return parse.grammar.invalidExpr;
	}
	immutable created = parse.grammar.exprCharClass(*lower.target, fp.dynarray.slice(ranges), negation, unicodePosMask, unicodeNegMask);
	if (created == parse.grammar.invalidExpr) failLower(lower, result, baseOffset, "allocation refused");
	return created;
}


// --- tests -------------------------------------------------------------------

version(unittest) static import fp.testing;

@system unittest {
	// Standard PEG syntax, cut/recovery extensions, annotations, and extension merging all parse cleanly via self-hosted ECRS CST.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string basePeg = "# base\n@top\nstmt <- 'let' ^missing_name ident '=' expr~missing_expr('0') ';'\n@token\n@semantic(identifier)\nident <- [a-zA-Z_][a-zA-Z0-9_]*\n@semantic(number)\nexpr <- ident / [0-9]+\n";
	auto first = parsePegInto(grammar, basePeg);
	scope(exit) free(first);
	assert(first.ok, "base PEG grammar loads cleanly through self-hosted parser");
	assert(first.rulesLoaded == 3, "three rules loaded");
	immutable stmtRule = parse.grammar.findRule(grammar, "stmt");
	immutable identRule = parse.grammar.findRule(grammar, "ident");
	immutable exprRule = parse.grammar.findRule(grammar, "expr");
	assert(stmtRule != parse.grammar.invalidRule, "stmt rule exists");
	assert(grammar.rules[stmtRule].topLevel == parse.grammar.TopLevelPolicy.topLevelItem, "@top annotation sets topLevelItem");
	assert(grammar.rules[identRule].semanticKind == parse.grammar.SemanticKind.identifier, "@semantic(identifier) sets SemanticKind.identifier");
	assert(grammar.rules[exprRule].semanticKind == parse.grammar.SemanticKind.number, "@semantic(number) sets SemanticKind.number");

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "loaded PEG grammar compiles cleanly");

	// All 12 `@semantic(kind)` names parse and map to the matching `SemanticKind`.
	parse.grammar.Grammar semanticGrammar;
	scope(exit) parse.grammar.free(semanticGrammar);
	static immutable string allSemanticsPeg =
		"@semantic(none)\nr0 <- 'a'\n" ~
		"@semantic(keyword)\nr1 <- 'b'\n" ~
		"@semantic(identifier)\nr2 <- 'c'\n" ~
		"@semantic(type)\nr3 <- 'd'\n" ~
		"@semantic(function)\nr4 <- 'e'\n" ~
		"@semantic(number)\nr5 <- 'f'\n" ~
		"@semantic(string)\nr6 <- 'g'\n" ~
		"@semantic( comment )\nr7 <- 'h'\n" ~
		"@semantic(operator)\nr8 <- 'i'\n" ~
		"@semantic(punctuation)\nr9 <- 'j'\n" ~
		"@semantic(parameter)\nr10 <- 'k'\n" ~
		"@semantic(variable)\nr11 <- 'l'\n";
	auto semanticLoaded = parsePegInto(semanticGrammar, allSemanticsPeg);
	scope(exit) free(semanticLoaded);
	assert(semanticLoaded.ok, "all twelve @semantic(kind) annotations load cleanly");
	static immutable parse.grammar.SemanticKind[12] expectedKinds = [
		parse.grammar.SemanticKind.none,
		parse.grammar.SemanticKind.keyword,
		parse.grammar.SemanticKind.identifier,
		parse.grammar.SemanticKind.type,
		parse.grammar.SemanticKind.function_,
		parse.grammar.SemanticKind.number,
		parse.grammar.SemanticKind.string_,
		parse.grammar.SemanticKind.comment,
		parse.grammar.SemanticKind.operator_,
		parse.grammar.SemanticKind.punctuation,
		parse.grammar.SemanticKind.parameter,
		parse.grammar.SemanticKind.variable,
	];
	foreach (i, expectedKind; expectedKinds)
		assert(semanticGrammar.rules[i].semanticKind == expectedKind, "@semantic(kind) maps to the expected SemanticKind");

	// Named `@action(name)` annotations and verbatim inline `{ ... }` action blocks (including nested braces, comments, and strings).
	parse.grammar.Grammar actionGrammar;
	scope(exit) parse.grammar.free(actionGrammar);
	static immutable string actionPeg =
		"@action(calc.add)\nadd <- num '+' num\n" ~
		"@action(doir)\nsub <- num '-' num { /* ignore } */ x := { \"{\" + '}' }; // don't break }\n }\n" ~
		"@token\nnum <- [0-9]+ { parse_int(text) }\n";
	auto actionLoaded = parsePegInto(actionGrammar, actionPeg);
	scope(exit) free(actionLoaded);
	assert(actionLoaded.ok, "@action(name) and inline { ... } blocks load cleanly");
	immutable addRule = parse.grammar.findRule(actionGrammar, "add");
	immutable subRule = parse.grammar.findRule(actionGrammar, "sub");
	immutable numRule = parse.grammar.findRule(actionGrammar, "num");
	assert(actionGrammar.rules[addRule].actionKind == parse.grammar.ActionKind.named, "@action(calc.add) sets ActionKind.named");
	assert(fp.string.equal(actionGrammar.rules[addRule].actionName, "calc.add"), "@action supports dotted names");
	assert(actionGrammar.rules[subRule].actionKind == parse.grammar.ActionKind.inlineSource, "inline block sets ActionKind.inlineSource");
	assert(fp.string.equal(actionGrammar.rules[subRule].actionName, "doir"), "combined @action(doir) tags inline block dialect");
	assert(fp.string.contains(actionGrammar.rules[subRule].actionSource, "x := { \"{\" + '}' }", 0), "inline block preserves nested braces and quotes verbatim");
	assert(actionGrammar.rules[numRule].actionKind == parse.grammar.ActionKind.inlineSource, "bare inline block sets ActionKind.inlineSource");
	assert(fp.string.size(actionGrammar.rules[numRule].actionName) == 0, "bare inline block has empty dialect tag");
	assert(fp.string.equal(actionGrammar.rules[numRule].actionSource, " parse_int(text) "), "inline block stores exact inner text");
}

@system unittest {
	// Full self-hosting fixed-point bootstrap: Stage 0 parses peg.peg -> Stage 1 parses peg.peg -> Stage 2 parses doir.peg and doir_plus.peg!
	static immutable string pegGrammarText = import("peg.peg");
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");

	// Stage 0 -> Stage 1: parse `peg.peg` with the bootstrap meta-grammar.
	parse.grammar.Grammar stage1Grammar;
	scope(exit) parse.grammar.free(stage1Grammar);
	auto stage1Loaded = parsePegInto(stage1Grammar, pegGrammarText);
	scope(exit) free(stage1Loaded);
	assert(stage1Loaded.ok, "Stage 0 parses peg.peg cleanly");
	assert(stage1Loaded.rulesLoaded == 54, "peg.peg defines all 54 meta-grammar rules");
	assert(stage1Loaded.fixitsLoaded == 1, "peg.peg defines its self-hosted PEG001 fix-it");
	assert(fp.dynarray.size(stage1Grammar.fixits.examples) == 1, "Stage 1 stores PEG001 in Grammar.fixits");
	assert(fp.string.equal(stage1Grammar.fixits.examples[0].code, "PEG001"), "Stage 1 preserves PEG001 code");
	immutable stage1Ident = parse.grammar.findRule(stage1Grammar, "Ident");
	assert(stage1Grammar.rules[stage1Ident].semanticKind == parse.grammar.SemanticKind.identifier, "Stage 1 preserves @semantic(identifier) from peg.peg");
	auto stage1Compiled = parse.grammar.compileGrammar(stage1Grammar);
	scope(exit) parse.grammar.free(stage1Compiled);
	assert(stage1Compiled.ok, "Stage 1 self-hosted PEG grammar compiles cleanly");

	// Stage 1 -> Stage 2: use Stage 1 (compiled from `peg.peg`!) to parse `peg.peg` itself into a lossless ECRS CST!
	auto stage1Parse = parse.vm.parseDocument(stage1Compiled, pegGrammarText);
	scope(exit) parse.vm.free(stage1Parse);
	assert(stage1Parse.ok, "Stage 1 self-parses peg.peg with zero errors");
	auto printedPeg = parse.cst.printLossless(stage1Parse.tree.store, stage1Parse.tree.root);
	assert(!printedPeg.isNull, "self-parsed peg.peg CST prints");
	scope(exit) fp.string.free(printedPeg.get);
	assert(fp.string.equal(printedPeg.get, pegGrammarText), "self-parsed peg.peg CST round-trips verbatim");

	parse.grammar.Grammar stage2Grammar;
	scope(exit) parse.grammar.free(stage2Grammar);
	auto stage2Loaded = lowerPegCst(stage2Grammar, stage1Compiled, stage1Parse.tree.store, stage1Parse.tree.root);
	scope(exit) free(stage2Loaded);
	assert(stage2Loaded.ok, "Stage 2 lowers cleanly from Stage 1's ECRS CST");
	assert(stage2Loaded.rulesLoaded == stage1Loaded.rulesLoaded, "Stage 2 matches Stage 1 rule count");
	assert(stage2Loaded.fixitsLoaded == stage1Loaded.fixitsLoaded, "Stage 2 matches Stage 1 fix-it count");
	assert(fp.dynarray.size(stage2Grammar.fixits.examples) == 1, "Stage 2 preserves PEG001 through self-hosting");
	immutable stage2String = parse.grammar.findRule(stage2Grammar, "StringLit");
	assert(stage2Grammar.rules[stage2String].semanticKind == parse.grammar.SemanticKind.string_, "Stage 2 preserves @semantic(string) through self-hosting");
	auto stage2Compiled = parse.grammar.compileGrammar(stage2Grammar);
	scope(exit) parse.grammar.free(stage2Compiled);
	assert(stage2Compiled.ok, "Stage 2 compiles cleanly");

	// Fixed-point check: Stage 2 parses `peg.peg` into the exact same CST node count as Stage 1!
	auto stage2Parse = parse.vm.parseDocument(stage2Compiled, pegGrammarText);
	scope(exit) parse.vm.free(stage2Parse);
	assert(stage2Parse.ok, "Stage 2 self-parses peg.peg cleanly");
	assert(parse.cst.nodeCount(stage2Parse.tree.store, stage2Parse.tree.root) == parse.cst.nodeCount(stage1Parse.tree.store, stage1Parse.tree.root), "Stage 1 and Stage 2 reach exact CST fixed point");

	// Now use Stage 2 (fully self-hosted from `peg.peg`!) to load `doir.peg` + `doir_plus.peg` and parse a real DOIR+ snippet!
	parse.grammar.Grammar doirGrammar;
	scope(exit) parse.grammar.free(doirGrammar);
	auto baseLoaded = parsePegWithMeta(doirGrammar, stage2Compiled, doirPeg);
	scope(exit) free(baseLoaded);
	assert(baseLoaded.ok, "Stage 2 self-hosted PEG parser loads doir.peg cleanly");
	auto plusLoaded = parsePegWithMeta(doirGrammar, stage2Compiled, doirPlusPeg);
	scope(exit) free(plusLoaded);
	assert(plusLoaded.ok, "Stage 2 self-hosted PEG parser extends with doir_plus.peg cleanly");
	parse.grammar.setStartRule(doirGrammar, parse.grammar.findRule(doirGrammar, "plus_program"));
	auto plusCompiled = parse.grammar.compileGrammar(doirGrammar);
	scope(exit) parse.grammar.free(plusCompiled);
	assert(plusCompiled.ok, "DOIR+ grammar loaded by Stage 2 compiles cleanly");

	auto sampleParsed = parse.vm.parseDocument(plusCompiled, "x := 5 : std.u64\n");
	scope(exit) parse.vm.free(sampleParsed);
	assert(sampleParsed.ok, "DOIR+ program parses cleanly with Stage-2-loaded grammar");
}

@system unittest {
	// Malformed PEG grammars and invalid annotations report clean errors without crashing.
	static immutable string[26] badInputs = [
		"rule <- 'unterminated",
		"rule <- [z-a]",
		"rule <- ( 'a'",
		"rule 'missing arrow'",
		"@semantic\nrule <- 'a'\n",
		"@semantic(unknown_kind)\nrule <- 'a'\n",
		"@action\nrule <- 'a'\n",
		"rule <- 'a' { unclosed\n",
		"@token(extra)\nrule <- 'a'\n",
		"expr <- 'a'\n| left add <- '+'\n",
		"@pratt(a, b)\nexpr <- 'a'\n",
		"@pratt\n@extend(expr, left, top)\nexpr <- 'a'\n",
		"@extend(expr, sideways, top)\nadd <- '+'\n",
		"@extend(expr, left, near: mul)\nadd <- '+'\n",
		"@fixit\nrule <- 'a'\n",
		"@fixit(E1) { good: \"b\", message: \"m\" }\n",
		"@fixit(E1) { bad: \"a\", message: \"m\" }\n",
		"@fixit(E1) { bad: \"a\", good: \"b\" }\n",
		"@fixit(E1) { bad: \"\", good: \"b\", message: \"m\" }\n",
		"@fixit(E1) { bad: ident, good: \"b\", message: \"m\" }\n",
		"@fixit(E1) { bad: \"a\", bad: \"x\", good: \"b\", message: \"m\" }\n",
		"@fixit(E1) { code: \"E2\", bad: \"a\", good: \"b\", message: \"m\" }\n",
		"@fixit(E1) { bad: \"a\", good: \"b\", message: \"m\", tier: bogus }\n",
		"@fixit(E1) { bad: \"a\", good: \"b\", message: \"m\", tier: \"fingerprint\" }\n",
		"@fixit(E1) { bad: \"a\", good: \"b\", message: \"m\", sample: \"bad\" }\n",
		"@fixit(E1) { bad: \"a\", good: \"b\", message: \"m\", extra: \"nope\" }\n",
	];
	foreach (bad; badInputs) {
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parsePegInto(grammar, bad);
		scope(exit) free(loaded);
		assert(!loaded.ok, "malformed PEG source is rejected");
		assert(fp.string.size(loaded.errorMessage) > 0, "malformed PEG reports an error message");
	}
}

@system unittest {
	// Embedded `@pratt` tiers, cross-file `@extend`, `nonassoc` rejection, keyword word boundaries, longest-literal-first matching, and `@pratt(none)`.
	static immutable string basePeg =
		"prog <- ws expr ws !.\n" ~
		"@pratt\n" ~
		"expr <- primary\n" ~
		"  -- power:\n" ~
		"  | right pow <- '^'\n" ~
		"  -- unary:\n" ~
		"  | prefix neg <- '-'\n" ~
		"  | prefix logicalNot <- 'not'\n" ~
		"  -- multiplicative:\n" ~
		"  | left mul <- '*'\n" ~
		"  -- additive:\n" ~
		"  | left add <- '+'\n" ~
		"  -- comparison:\n" ~
		"  | nonassoc eq <- '=='\n" ~
		"  | nonassoc lt <- '<'\n" ~
		"  -- assign:\n" ~
		"  | right assign <- '='\n" ~
		"  | right addAssign <- '+='\n" ~
		"primary <- '(' ws expr ws ')' / num / ident\n" ~
		"@token\nnum <- [0-9]+\n" ~
		"@token\nident <- [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@trivia\nws <- [ \\t]*\n";

	static immutable string extPeg =
		"@extend(expr, postfix, top)\n" ~
		"bang <- '!'\n" ~
		"@extend(expr, left, below: multiplicative)\n" ~
		"pipe <- '|>'\n" ~
		"@extend(expr, left, above: pipe)\n" ~
		"backtickOp <- '`' ws ident ws '`'\n" ~
		"@extend(expr, left, same: add)\n" ~
		"concat <- '++'\n" ~
		"@extend(expr, right, bottom)\n" ~
		"seqAssign <- ':='\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto baseLoaded = parsePegInto(grammar, basePeg);
	scope(exit) free(baseLoaded);
	assert(baseLoaded.ok, "base Pratt PEG loads cleanly");
	auto extLoaded = parsePegInto(grammar, extPeg);
	scope(exit) free(extLoaded);
	assert(extLoaded.ok, "extension @extend PEG loads cleanly");

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "combined @pratt + @extend grammar compiles cleanly");

	const exprRuleId = parse.grammar.findCompiledRule(compiled, "expr");
	// Longest-literal-first prevents `+` from splitting `+=` inside tighter `==` RHS.
	auto prefixCase = parse.vm.parseDocument(compiled, "a == b += c");
	scope(exit) parse.vm.free(prefixCase);
	assert(prefixCase.ok, "a == b += c parses cleanly without splitting +=");
	const exprEntity = findChildByRule(prefixCase.tree.store, prefixCase.tree.root, exprRuleId);
	assert(exprEntity != ecrs.registry.invalidEntity, "located expr CST node");
	const outerOp = parse.cst.childrenOf(prefixCase.tree.store, exprEntity)[0];
	assert(parse.cst.syntaxNodeOf(prefixCase.tree.store, outerOp).ruleId == parse.grammar.findCompiledRule(compiled, "addAssign"), "outer node of `a == b += c` is addAssign");

	// Auto word-boundary on `'not'`: `not x` is prefix logicalNot, while `nothing` is a plain identifier.
	auto wordCase = parse.vm.parseDocument(compiled, "not nothing");
	scope(exit) parse.vm.free(wordCase);
	assert(wordCase.ok, "`not nothing` parses cleanly with keyword boundary");
	const wordExpr = findChildByRule(wordCase.tree.store, wordCase.tree.root, exprRuleId);
	assert(wordExpr != ecrs.registry.invalidEntity, "located expr CST node for word boundary test");
	const notNode = parse.cst.childrenOf(wordCase.tree.store, wordExpr)[0];
	assert(parse.cst.syntaxNodeOf(wordCase.tree.store, notNode).ruleId == parse.grammar.findCompiledRule(compiled, "logicalNot"), "`not` parses as logicalNot prefix");

	// Non-associative comparison allows `1 < 2 + 3` and `(1 < 2) < 3`, rejects `1 < 2 < 3` and `1 < 2 == 3`.
	auto validCmp = parse.vm.parseDocument(compiled, "1 < 2 + 3");
	scope(exit) parse.vm.free(validCmp);
	assert(validCmp.ok, "1 < 2 + 3 parses cleanly");
	auto parenCmp = parse.vm.parseDocument(compiled, "(1 < 2) < 3");
	scope(exit) parse.vm.free(parenCmp);
	assert(parenCmp.ok, "(1 < 2) < 3 parses cleanly");
	auto badChain = parse.vm.parseDocument(compiled, "1 < 2 < 3");
	scope(exit) parse.vm.free(badChain);
	assert(!badChain.ok, "chained nonassoc `1 < 2 < 3` is rejected");
	auto badMixed = parse.vm.parseDocument(compiled, "1 < 2 == 3");
	scope(exit) parse.vm.free(badMixed);
	assert(!badMixed.ok, "same-tier nonassoc `1 < 2 == 3` is rejected");

	// Cross-file extensions (`bang`, `backtickOp`, `pipe`, `concat`, `seqAssign`) round-trip losslessly and nest at their anchored tiers.
	static immutable string extInput = "x := a! + b `op` c |> f * d ++ e";
	auto extParsed = parse.vm.parseDocument(compiled, extInput);
	scope(exit) parse.vm.free(extParsed);
	assert(extParsed.ok, "cross-file @extend expression parses cleanly");
	auto printed = parse.cst.printLossless(extParsed.tree.store, extParsed.tree.root);
	assert(!printed.isNull, "extended Pratt CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, extInput), "extended Pratt CST round-trips verbatim");
	const extRoot = findChildByRule(extParsed.tree.store, extParsed.tree.root, exprRuleId);
	assert(extRoot != ecrs.registry.invalidEntity, "located expr CST node for extended input");
	const extTop = parse.cst.childrenOf(extParsed.tree.store, extRoot)[0];
	assert(parse.cst.syntaxNodeOf(extParsed.tree.store, extTop).ruleId == parse.grammar.findCompiledRule(compiled, "seqAssign"), "bottom @extend `seqAssign` is outermost node");

	// `@pratt(none)` explicitly disables trivia skipping, and compound atom expression synthesizes an atom rule.
	parse.grammar.Grammar noTriviaGrammar;
	scope(exit) parse.grammar.free(noTriviaGrammar);
	auto noTriviaLoaded = parsePegInto(noTriviaGrammar, "prog <- expr !.\n@pratt(none)\nexpr <- '(' expr ')' / [0-9]+\n  | left add <- '+'\n@trivia\nws <- ' '*\n");
	scope(exit) free(noTriviaLoaded);
	assert(noTriviaLoaded.ok, "@pratt(none) with compound atom loads cleanly");
	auto noTriviaCompiled = parse.grammar.compileGrammar(noTriviaGrammar);
	scope(exit) parse.grammar.free(noTriviaCompiled);
	assert(noTriviaCompiled.ok, "@pratt(none) grammar compiles");
	auto tightOk = parse.vm.parseDocument(noTriviaCompiled, "1+(2+3)");
	scope(exit) parse.vm.free(tightOk);
	assert(tightOk.ok, "tight expression without spaces parses under @pratt(none)");
	auto spacedFail = parse.vm.parseDocument(noTriviaCompiled, "1 + 2");
	scope(exit) parse.vm.free(spacedFail);
	assert(!spacedFail.ok, "spaces rejected under @pratt(none)");

	// Invalid @extend target rule or unknown anchor fails cleanly at compileGrammar time with `WarningKind.invalidPratt`.
	parse.grammar.Grammar badAnchorGrammar;
	scope(exit) parse.grammar.free(badAnchorGrammar);
	auto badAnchorLoaded = parsePegInto(badAnchorGrammar, "@pratt\nexpr <- '1'\n  | left add <- '+'\n@extend(expr, left, below: missingTier)\nsub <- '-'\n");
	scope(exit) free(badAnchorLoaded);
	assert(badAnchorLoaded.ok, "syntactically valid @extend loads before compile-time anchor check");
	auto badAnchorCompiled = parse.grammar.compileGrammar(badAnchorGrammar);
	scope(exit) parse.grammar.free(badAnchorCompiled);
	assert(!badAnchorCompiled.ok, "unknown @extend anchor fails compileGrammar");
	assert(fp.dynarray.size(badAnchorCompiled.warnings) > 0, "compileGrammar reports invalidPratt diagnostic");
	assert(badAnchorCompiled.warnings[0].kind == parse.grammar.WarningKind.invalidPratt, "warning kind is invalidPratt");
}

@system unittest {
	// Built-in O(1) Unicode property classes (`\p{...}` / `\P{...}`) work standalone, inside `[...]`, negated, merged across choices, and reject unknown names cleanly.
	static immutable string unicodePeg =
		"prog <- ws (item ws)* !.\n" ~
		"item <- hexLit / ident / num / word\n" ~
		"@token\n" ~
		"ident <- [\\p{XID_Start}_] ('.' / \\p{XID_Continue})*\n" ~
		"@token\n" ~
		"hexLit <- '0x' \\p{Hex_Digit}+\n" ~
		"@token\n" ~
		"num <- \\p{Nd}+\n" ~
		"@token\n" ~
		"word <- \\P{White_Space}+\n" ~
		"@trivia\n" ~
		"ws <- \\p{White_Space}*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parsePegInto(grammar, unicodePeg);
	scope(exit) free(loaded);
	assert(loaded.ok, "Unicode property PEG grammar loads cleanly");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "Unicode property PEG grammar compiles cleanly");

	static immutable string sample = "αβγ.café\u3000世界_1\u00A0\U0001D400x\t0x1Aｆ9\n٠١٢ ###\n";
	auto parsed = parse.vm.parseDocument(compiled, sample);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "Unicode identifiers, ideographic spaces, fullwidth hex, Arabic digits, and non-whitespace words parse cleanly");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "Unicode CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, sample), "Unicode CST round-trips UTF-8 verbatim");

	// Negated class with embedded `\p{...}` and embedded `\P{...}` inside `[...]`.
	parse.grammar.Grammar negGrammar;
	scope(exit) parse.grammar.free(negGrammar);
	auto negLoaded = parsePegInto(negGrammar, "prog <- [^\\p{White_Space}]+ [\\p{White_Space}]+ [\\P{White_Space}]+ !.\n");
	scope(exit) free(negLoaded);
	assert(negLoaded.ok, "negated and embedded Unicode classes load cleanly");
	auto negCompiled = parse.grammar.compileGrammar(negGrammar);
	scope(exit) parse.grammar.free(negCompiled);
	assert(negCompiled.ok, "negated and embedded Unicode classes compile cleanly");
	auto negParsed = parse.vm.parseDocument(negCompiled, "héllo\u3000世界");
	scope(exit) parse.vm.free(negParsed);
	assert(negParsed.ok, "negated and embedded Unicode classes match UTF-8 cleanly");

	// Unknown or unterminated Unicode property names report clear load errors.
	parse.grammar.Grammar badProp;
	scope(exit) parse.grammar.free(badProp);
	auto badStandalone = parsePegInto(badProp, "start <- \\p{NoSuchProp}\n");
	scope(exit) free(badStandalone);
	assert(!badStandalone.ok, "unknown standalone Unicode property fails cleanly");
	auto badInClass = parsePegInto(badProp, "start <- [\\p{NoSuchProp}]\n");
	scope(exit) free(badInClass);
	assert(!badInClass.ok, "unknown in-class Unicode property fails cleanly");
	auto badUnterm = parsePegInto(badProp, "start <- [\\p{XID_Start]\n");
	scope(exit) free(badUnterm);
	assert(!badUnterm.ok, "unterminated in-class Unicode property fails cleanly");
}

@system unittest {
	// Declarative `@fixit` blocks load inline alongside rules and Pratt tables, or from standalone fix-it extension files, and survive allocation refusals cleanly.
	static immutable string grammarWithFixits =
		"prog <- ws stmt* !.\n" ~
		"@pratt\n" ~
		"expr <- num\n" ~
		"  | left add <- '+'\n" ~
		"@fixit(E001) {\n" ~
		"	bad:     \"let $name:ident := $value:num\"\n" ~
		"	good:    \"let $name = $value\"\n" ~
		"	message: \"use `=` instead of `:=`\"\n" ~
		"	title:   \"Replace `:=` with `=`\"\n" ~
		"	sample:  name = \"count\", value = \"42\"\n" ~
		"}\n" ~
		"stmt <- 'let' ws ident ws '=' ws expr ws ';' ws\n" ~
		"@token\nident <- [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@token\nnum <- [0-9]+\n" ~
		"@trivia\nws <- [ \\t\\r\\n]*\n";

	static immutable string extraFixitsOnly =
		"@fixit(\"E-002\") {\n" ~
		"	tier:    fingerprint,\n" ~
		"	bad:     'let x = 1',\n" ~
		"	good:    'let x = 1;',\n" ~
		"	message: 'missing semicolon';\n" ~
		"}\n" ~
		"@fixit {\n" ~
		"	code:    E003\n" ~
		"	tier:    errorProduction\n" ~
		"	bad:     \"var $name:ident = $value:num\"\n" ~
		"	good:    \"let $name = $value\"\n" ~
		"	message: \"use `let` instead of `var`\"\n" ~
		"	sample:  name = \"item\"\n" ~
		"	sample:  value = \"7\"\n" ~
		"}\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto baseLoaded = parsePegInto(grammar, grammarWithFixits);
	scope(exit) free(baseLoaded);
	assert(baseLoaded.ok, "grammar mixing rules, @pratt, and @fixit loads cleanly");
	assert(baseLoaded.rulesLoaded == 6, "base grammar loaded six rules including inline Pratt arm");
	assert(baseLoaded.fixitsLoaded == 1, "base grammar loaded one @fixit");

	auto extLoaded = parsePegInto(grammar, extraFixitsOnly);
	scope(exit) free(extLoaded);
	assert(extLoaded.ok, "standalone fix-its-only .peg file loads cleanly");
	assert(extLoaded.rulesLoaded == 0, "standalone fix-its file defines zero rules");
	assert(extLoaded.fixitsLoaded == 2, "standalone fix-its file loaded two @fixit blocks");
	assert(fp.dynarray.size(grammar.fixits.examples) == 3, "Grammar.fixits holds all three examples in order");

	assert(fp.string.equal(grammar.fixits.examples[0].code, "E001"), "first code matches");
	assert(fp.string.equal(grammar.fixits.examples[0].fixTitle, "Replace `:=` with `=`"), "first title matches");
	assert(grammar.fixits.examples[0].tier == parse.grammar.FixitTier.automatic, "first tier defaults to automatic");
	assert(fp.dynarray.size(grammar.fixits.examples[0].samples) == 2, "comma-separated samples parsed");
	assert(fp.string.equal(grammar.fixits.examples[0].samples[0].name, "name"), "first sample name matches");
	assert(fp.string.equal(grammar.fixits.examples[0].samples[1].sampleText, "42"), "second sample text matches");

	assert(fp.string.equal(grammar.fixits.examples[1].code, "E-002"), "quoted header code matches");
	assert(grammar.fixits.examples[1].tier == parse.grammar.FixitTier.fingerprint, "explicit fingerprint tier matches");
	assert(fp.string.equal(grammar.fixits.examples[1].fixTitle, "missing semicolon"), "omitted title defaults to message");

	assert(fp.string.equal(grammar.fixits.examples[2].code, "E003"), "body code field matches");
	assert(grammar.fixits.examples[2].tier == parse.grammar.FixitTier.errorProduction, "explicit errorProduction tier matches");
	assert(fp.dynarray.size(grammar.fixits.examples[2].samples) == 2, "repeated sample lines parsed");

	// Allocation refusal during `@fixit` lowering cleans up without leaking.
	auto meta = buildPegMetaGrammar();
	scope(exit) parse.grammar.free(meta);
	auto compiledMeta = parse.grammar.compileGrammar(meta);
	scope(exit) parse.grammar.free(compiledMeta);
	auto parsedFixit = parse.vm.parseDocument(compiledMeta, extraFixitsOnly);
	scope(exit) parse.vm.free(parsedFixit);
	assert(parsedFixit.ok, "extra fix-its CST parses cleanly");

	for (size_t budget = 0; budget < 40; ++budget) {
		parse.grammar.Grammar trial;
		immutable previous = fp.testing.limitAllocations(budget);
		auto lowered = lowerPegCst(trial, compiledMeta, parsedFixit.tree.store, parsedFixit.tree.root);
		fp.testing.restoreAllocator(previous);
		immutable ok = lowered.ok;
		free(lowered);
		parse.grammar.free(trial);
		if (ok) break;
	}
}
