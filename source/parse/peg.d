/// Self-hosted PEG grammar loader built directly on `libparse`: parses `.peg` text into an ECRS CST using `parse.vm` and lowers the ECRS CST into a `parse.grammar.Grammar`.
/// Supports standard PEG syntax, Unicode character classes, grammar extension merging, cut (`^` / `^label`), recovery (`~label(...)`), rule annotations (`@skipped`, `@token`, `@inline`, `@symbol`, `@fold`, `@top`, `@braces`, `@parens`, `@brackets`, `@semantic(kind)`, `@action(name)`, `@pratt`, `@extend(...)`), inline Pratt precedence tiers and arms, declarative `@fixit` blocks, and trailing verbatim inline `{ ... }` action blocks.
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
	LowerContext lower;
	lower.target = &grammar;
	lower.meta = &metaGrammar;
	lower.store = &store;
	lower.root = root;
	lower.defaultSkipRule = grammar.defaultSkipRule;
	lower.ids = resolveMetaIds(metaGrammar);
	scope(exit) fp.dynarray.free(lower.templates);

	size_t directivesLoaded = 0;
	if (!prescanPegTopLevel(lower, directivesLoaded, result)) return result;

	const kids = parse.cst.childrenOf(store, root);
	foreach (child; kids) {
		immutable node = parse.cst.syntaxNodeOf(store, child);
		if (node.ruleId == lower.ids.ruleDef) {
			if (lower.ids.ruleParams != parse.grammar.invalidRule && findChildByRule(store, child, lower.ids.ruleParams) != ecrs.registry.invalidEntity)
				continue;
			if (!lowerRuleDef(lower, child, result)) return result;
			result.rulesLoaded += 1;
		} else if (lower.ids.fixitDef != parse.grammar.invalidRule && node.ruleId == lower.ids.fixitDef) {
			if (!lowerFixitDef(lower, child, result)) return result;
			result.fixitsLoaded += 1;
		}
	}
	if (result.rulesLoaded == 0 && result.fixitsLoaded == 0 && directivesLoaded == 0) {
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
	parse.grammar.RuleId ruleParams = parse.grammar.invalidRule;
	parse.grammar.RuleId ruleArrow = parse.grammar.invalidRule;
	parse.grammar.RuleId directive = parse.grammar.invalidRule;
	parse.grammar.RuleId directiveName = parse.grammar.invalidRule;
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
	parse.grammar.RuleId captureExpr = parse.grammar.invalidRule;
	parse.grammar.RuleId fieldExpr = parse.grammar.invalidRule;
	parse.grammar.RuleId postfix = parse.grammar.invalidRule;
	parse.grammar.RuleId postfixOp = parse.grammar.invalidRule;
	parse.grammar.RuleId starOp = parse.grammar.invalidRule;
	parse.grammar.RuleId plusOp = parse.grammar.invalidRule;
	parse.grammar.RuleId optOp = parse.grammar.invalidRule;
	parse.grammar.RuleId repeatOp = parse.grammar.invalidRule;
	parse.grammar.RuleId recoverOp = parse.grammar.invalidRule;
	parse.grammar.RuleId recoverBody = parse.grammar.invalidRule;
	parse.grammar.RuleId primary = parse.grammar.invalidRule;
	parse.grammar.RuleId group = parse.grammar.invalidRule;
	parse.grammar.RuleId anyDot = parse.grammar.invalidRule;
	parse.grammar.RuleId backrefTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId builtinExpr = parse.grammar.invalidRule;
	parse.grammar.RuleId builtinArgList = parse.grammar.invalidRule;
	parse.grammar.RuleId keywordTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId stringTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId classTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId unicodeTerm = parse.grammar.invalidRule;
	parse.grammar.RuleId templateCall = parse.grammar.invalidRule;
	parse.grammar.RuleId ruleRef = parse.grammar.invalidRule;
	parse.grammar.RuleId ident = parse.grammar.invalidRule;
	parse.grammar.RuleId attrName = parse.grammar.invalidRule;
	parse.grammar.RuleId attrKey = parse.grammar.invalidRule;
	parse.grammar.RuleId attrValue = parse.grammar.invalidRule;
	parse.grammar.RuleId tierName = parse.grammar.invalidRule;
	parse.grammar.RuleId fixity = parse.grammar.invalidRule;
	parse.grammar.RuleId labelName = parse.grammar.invalidRule;
	parse.grammar.RuleId repeatNum = parse.grammar.invalidRule;
	parse.grammar.RuleId builtinName = parse.grammar.invalidRule;
	parse.grammar.RuleId keywordLit = parse.grammar.invalidRule;
	parse.grammar.RuleId caseFlag = parse.grammar.invalidRule;
	parse.grammar.RuleId stringLit = parse.grammar.invalidRule;
	parse.grammar.RuleId charClass = parse.grammar.invalidRule;
	parse.grammar.RuleId unicodeClass = parse.grammar.invalidRule;
	parse.grammar.RuleId spacing = parse.grammar.invalidRule;
}

private void allocateMetaExtraRuleIds(ref parse.grammar.Grammar meta, ref MetaRuleIds ids) {
	ids.ruleParams = parse.grammar.addRule(meta, "RuleParams");
	ids.ruleArrow = parse.grammar.addRule(meta, "RuleArrow");
	ids.directive = parse.grammar.addRule(meta, "Directive");
	ids.directiveName = parse.grammar.addRule(meta, "DirectiveName");
	ids.captureExpr = parse.grammar.addRule(meta, "CaptureExpr");
	ids.fieldExpr = parse.grammar.addRule(meta, "FieldExpr");
	ids.repeatOp = parse.grammar.addRule(meta, "RepeatOp");
	ids.backrefTerm = parse.grammar.addRule(meta, "BackrefTerm");
	ids.builtinExpr = parse.grammar.addRule(meta, "BuiltinExpr");
	ids.builtinArgList = parse.grammar.addRule(meta, "BuiltinArgList");
	ids.keywordTerm = parse.grammar.addRule(meta, "KeywordTerm");
	ids.templateCall = parse.grammar.addRule(meta, "TemplateCall");
	ids.repeatNum = parse.grammar.addRule(meta, "RepeatNum");
	ids.builtinName = parse.grammar.addRule(meta, "BuiltinName");
	ids.keywordLit = parse.grammar.addRule(meta, "KeywordLit");
	ids.caseFlag = parse.grammar.addRule(meta, "CaseFlag");
}

private void resolveMetaExtraIds(ref const parse.grammar.CompiledGrammar meta, ref MetaRuleIds ids) {
	ids.ruleParams = parse.grammar.findCompiledRule(meta, "RuleParams");
	ids.ruleArrow = parse.grammar.findCompiledRule(meta, "RuleArrow");
	ids.directive = parse.grammar.findCompiledRule(meta, "Directive");
	ids.directiveName = parse.grammar.findCompiledRule(meta, "DirectiveName");
	ids.captureExpr = parse.grammar.findCompiledRule(meta, "CaptureExpr");
	ids.fieldExpr = parse.grammar.findCompiledRule(meta, "FieldExpr");
	ids.repeatOp = parse.grammar.findCompiledRule(meta, "RepeatOp");
	ids.backrefTerm = parse.grammar.findCompiledRule(meta, "BackrefTerm");
	ids.builtinExpr = parse.grammar.findCompiledRule(meta, "BuiltinExpr");
	ids.builtinArgList = parse.grammar.findCompiledRule(meta, "BuiltinArgList");
	ids.keywordTerm = parse.grammar.findCompiledRule(meta, "KeywordTerm");
	ids.templateCall = parse.grammar.findCompiledRule(meta, "TemplateCall");
	ids.repeatNum = parse.grammar.findCompiledRule(meta, "RepeatNum");
	ids.builtinName = parse.grammar.findCompiledRule(meta, "BuiltinName");
	ids.keywordLit = parse.grammar.findCompiledRule(meta, "KeywordLit");
	ids.caseFlag = parse.grammar.findCompiledRule(meta, "CaseFlag");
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
	allocateMetaExtraRuleIds(meta, ids);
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
	resolveMetaExtraIds(meta, ids);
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

private bool defineMetaExtraLexicalRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId identExpr, parse.grammar.ExprId notIdentContinue) {
	static immutable uint[2][1] digits = [['0', '9']];
	immutable repeatNumExpr = parse.grammar.exprOneOrMore(meta, parse.grammar.exprCharClass(meta, digits[]));
	immutable kwEscape = seqOf(meta, [parse.grammar.exprLiteral(meta, "\\"), parse.grammar.exprAnyChar(meta)]);
	immutable kwPlain = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, "`")), parse.grammar.exprAnyChar(meta)]);
	immutable kwLitExpr = seqOf(meta, [
		parse.grammar.exprLiteral(meta, "`"),
		parse.grammar.exprOneOrMore(meta, choiceOf(meta, [kwEscape, kwPlain])),
		parse.grammar.exprLiteral(meta, "`"),
	]);
	immutable caseFlagExpr = seqOf(meta, [parse.grammar.exprLiteral(meta, "i"), notIdentContinue]);
	immutable arrowExpr = choiceOf(meta, [
		parse.grammar.exprLiteral(meta, "<-"),
		parse.grammar.exprLiteral(meta, "/="),
		parse.grammar.exprLiteral(meta, "=/"),
	]);
	immutable dirWord = choiceOf(meta, [
		parse.grammar.exprLiteral(meta, "indent_policy"),
		parse.grammar.exprLiteral(meta, "default_skip"),
		parse.grammar.exprLiteral(meta, "word"),
	]);
	immutable dirNameExpr = seqOf(meta, [dirWord, notIdentContinue]);
	if (repeatNumExpr == parse.grammar.invalidExpr || kwLitExpr == parse.grammar.invalidExpr || caseFlagExpr == parse.grammar.invalidExpr || arrowExpr == parse.grammar.invalidExpr || dirNameExpr == parse.grammar.invalidExpr)
		return false;
	parse.grammar.setRuleBody(meta, ids.repeatNum, repeatNumExpr);
	parse.grammar.setRuleBody(meta, ids.builtinName, identExpr);
	parse.grammar.setRuleBody(meta, ids.keywordLit, kwLitExpr);
	parse.grammar.setRuleBody(meta, ids.caseFlag, caseFlagExpr);
	parse.grammar.setRuleBody(meta, ids.ruleArrow, arrowExpr);
	parse.grammar.setRuleBody(meta, ids.directiveName, dirNameExpr);
	return true;
}

private bool defineMetaLexicalRules(ref parse.grammar.Grammar meta, MetaRuleIds ids) {
	static immutable uint[2][3] identStart = [['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][4] identContinue = [['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][5] attrValueContinue = [['.', '.'], ['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
	static immutable uint[2][4] wsChars = [['\t', '\t'], ['\n', '\n'], ['\r', '\r'], [' ', ' ']];
	static immutable uint[2][2] hsChars = [['\t', '\t'], [' ', ' ']];
	static immutable uint[2][2] eolChars = [['\n', '\n'], ['\r', '\r']];

	immutable identExpr = seqOf(meta, [parse.grammar.exprCharClass(meta, identStart[]), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprCharClass(meta, identContinue[]))]);
	immutable attrValueExpr = seqOf(meta, [parse.grammar.exprCharClass(meta, identContinue[]), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprCharClass(meta, attrValueContinue[]))]);
	immutable notIdentContinue = parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, identContinue[]));
	immutable stringExpr = choiceOf(meta, [buildQuotedBody(meta, "'"), buildQuotedBody(meta, "\"")]);

	immutable hsStar = parse.grammar.exprZeroOrMore(meta, parse.grammar.exprCharClass(meta, hsChars[]));
	immutable classEscape = seqOf(meta, [parse.grammar.exprLiteral(meta, "\\"), parse.grammar.exprAnyChar(meta)]);
	immutable subSep = seqOf(meta, [hsStar, parse.grammar.exprLiteral(meta, "--")]);
	immutable classPlain = seqOf(meta, [parse.grammar.exprNot(meta, choiceOf(meta, [parse.grammar.exprLiteral(meta, "]"), subSep])), parse.grammar.exprAnyChar(meta)]);
	immutable rhsPlain = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, "]")), parse.grammar.exprAnyChar(meta)]);
	immutable rhsItems = parse.grammar.exprOneOrMore(meta, choiceOf(meta, [classEscape, rhsPlain]));
	immutable classSub = seqOf(meta, [hsStar, parse.grammar.exprLiteral(meta, "--"), hsStar, choiceOf(meta, [parse.grammar.exprRuleRef(meta, ids.charClass), rhsItems])]);
	immutable classExpr = seqOf(meta, [
		parse.grammar.exprLiteral(meta, "["),
		parse.grammar.exprOptional(meta, parse.grammar.exprLiteral(meta, "^")),
		parse.grammar.exprZeroOrMore(meta, choiceOf(meta, [classEscape, classPlain])),
		parse.grammar.exprOptional(meta, classSub),
		parse.grammar.exprLiteral(meta, "]"),
	]);

	immutable commentChar = seqOf(meta, [parse.grammar.exprNot(meta, parse.grammar.exprCharClass(meta, eolChars[])), parse.grammar.exprAnyChar(meta)]);
	immutable comment = seqOf(meta, [parse.grammar.exprLiteral(meta, "#"), parse.grammar.exprZeroOrMore(meta, commentChar)]);
	immutable spacingExpr = parse.grammar.exprZeroOrMore(meta, choiceOf(meta, [parse.grammar.exprCharClass(meta, wsChars[]), comment]));

	if (identExpr == parse.grammar.invalidExpr || attrValueExpr == parse.grammar.invalidExpr || notIdentContinue == parse.grammar.invalidExpr || stringExpr == parse.grammar.invalidExpr || classExpr == parse.grammar.invalidExpr || spacingExpr == parse.grammar.invalidExpr)
		return false;
	parse.grammar.setRuleBody(meta, ids.ident, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrName, identExpr);
	parse.grammar.setRuleBody(meta, ids.fixitKey, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrKey, identExpr);
	parse.grammar.setRuleBody(meta, ids.attrValue, attrValueExpr);
	parse.grammar.setRuleBody(meta, ids.tierName, identExpr);
	parse.grammar.setRuleBody(meta, ids.labelName, identExpr);
	immutable fixityWord = choiceOf(meta, [
		parse.grammar.exprLiteral(meta, "ternary"),
		parse.grammar.exprLiteral(meta, "postfix"),
		parse.grammar.exprLiteral(meta, "prefix"),
		parse.grammar.exprLiteral(meta, "nonassoc"),
		parse.grammar.exprLiteral(meta, "right"),
		parse.grammar.exprLiteral(meta, "left"),
	]);
	immutable fixityExpr = seqOf(meta, [fixityWord, notIdentContinue]);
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
	return defineMetaExtraLexicalRules(meta, ids, identExpr, notIdentContinue);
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

	immutable topItem = choiceOf(meta, [parse.grammar.exprRuleRef(meta, ids.fixitDef), parse.grammar.exprRuleRef(meta, ids.directive), parse.grammar.exprRuleRef(meta, ids.ruleDef)]);
	if (!setRuleSeq(meta, ids.grammar, [ws, parse.grammar.exprOneOrMore(meta, topItem), eof])) return false;
	if (!setRuleSeq(meta, ids.ruleDef, [
		parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.attribute)),
		parse.grammar.exprRuleRef(meta, ids.ident),
		parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.ruleParams)),
		ws,
		parse.grammar.exprRuleRef(meta, ids.ruleArrow),
		ws,
		parse.grammar.exprRuleRef(meta, ids.choice),
		parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.actionBlock)),
		parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.prattItem)),
	])) return false;
	immutable paramTail = seqOf(meta, [parse.grammar.exprLiteral(meta, ","), ws, parse.grammar.exprRuleRef(meta, ids.ident), ws]);
	if (!setRuleSeq(meta, ids.ruleParams, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.ident), ws, parse.grammar.exprZeroOrMore(meta, paramTail), parse.grammar.exprLiteral(meta, ")")])) return false;
	if (!setRuleSeq(meta, ids.directive, [parse.grammar.exprLiteral(meta, "@"), parse.grammar.exprRuleRef(meta, ids.directiveName), parse.grammar.exprRuleRef(meta, ids.attrArgs), ws])) return false;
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

	immutable headerRule = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.ident), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.ruleParams)), ws, parse.grammar.exprRuleRef(meta, ids.ruleArrow)]);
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
	immutable strArg = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.stringLit), ws]);
	immutable plainArg = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.attrValue), ws]);
	if (!setRuleChoice(meta, ids.attrItem, [parse.grammar.exprRuleRef(meta, ids.attrKeyValue), strArg, plainArg])) return false;
	immutable attrValChoice = choiceOf(meta, [parse.grammar.exprRuleRef(meta, ids.stringLit), parse.grammar.exprRuleRef(meta, ids.attrValue)]);
	if (!setRuleSeq(meta, ids.attrKeyValue, [parse.grammar.exprRuleRef(meta, ids.attrKey), ws, parse.grammar.exprLiteral(meta, ":"), ws, attrValChoice, ws])) return false;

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
		parse.grammar.exprRuleRef(meta, ids.ruleArrow),
		ws,
		parse.grammar.exprRuleRef(meta, ids.choice),
		parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.actionBlock)),
	]);
}

private bool defineMetaPrimaryRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	if (!setRuleChoice(meta, ids.primary, [
		parse.grammar.exprRuleRef(meta, ids.group),
		parse.grammar.exprRuleRef(meta, ids.anyDot),
		parse.grammar.exprRuleRef(meta, ids.backrefTerm),
		parse.grammar.exprRuleRef(meta, ids.builtinExpr),
		parse.grammar.exprRuleRef(meta, ids.keywordTerm),
		parse.grammar.exprRuleRef(meta, ids.stringTerm),
		parse.grammar.exprRuleRef(meta, ids.classTerm),
		parse.grammar.exprRuleRef(meta, ids.unicodeTerm),
		parse.grammar.exprRuleRef(meta, ids.templateCall),
		parse.grammar.exprRuleRef(meta, ids.ruleRef),
	])) return false;
	if (!setRuleSeq(meta, ids.group, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprLiteral(meta, ")"), ws])) return false;
	if (!setRuleSeq(meta, ids.anyDot, [parse.grammar.exprLiteral(meta, "."), ws])) return false;
	immutable backrefPrefix = choiceOf(meta, [parse.grammar.exprLiteral(meta, "i$"), parse.grammar.exprLiteral(meta, "$")]);
	if (!setRuleSeq(meta, ids.backrefTerm, [backrefPrefix, parse.grammar.exprRuleRef(meta, ids.ident), ws])) return false;
	immutable builtinArgs = seqOf(meta, [ws, parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.builtinArgList), ws, parse.grammar.exprLiteral(meta, ")")]);
	if (!setRuleSeq(meta, ids.builtinExpr, [parse.grammar.exprLiteral(meta, "<"), ws, parse.grammar.exprRuleRef(meta, ids.builtinName), parse.grammar.exprOptional(meta, builtinArgs), ws, parse.grammar.exprLiteral(meta, ">"), ws])) return false;
	immutable bArgTail = seqOf(meta, [parse.grammar.exprLiteral(meta, ","), ws, parse.grammar.exprRuleRef(meta, ids.choice)]);
	if (!setRuleSeq(meta, ids.builtinArgList, [parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprZeroOrMore(meta, bArgTail)])) return false;
	if (!setRuleSeq(meta, ids.keywordTerm, [parse.grammar.exprRuleRef(meta, ids.keywordLit), ws])) return false;
	if (!setRuleSeq(meta, ids.stringTerm, [parse.grammar.exprRuleRef(meta, ids.stringLit), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.caseFlag)), ws])) return false;
	if (!setRuleSeq(meta, ids.classTerm, [parse.grammar.exprRuleRef(meta, ids.charClass), ws])) return false;
	if (!setRuleSeq(meta, ids.unicodeTerm, [parse.grammar.exprRuleRef(meta, ids.unicodeClass), ws])) return false;
	immutable callArgTail = seqOf(meta, [parse.grammar.exprLiteral(meta, ","), ws, parse.grammar.exprRuleRef(meta, ids.choice)]);
	if (!setRuleSeq(meta, ids.templateCall, [parse.grammar.exprRuleRef(meta, ids.ident), parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprZeroOrMore(meta, callArgTail), parse.grammar.exprLiteral(meta, ")"), ws])) return false;
	return setRuleSeq(meta, ids.ruleRef, [parse.grammar.exprRuleRef(meta, ids.ident), ws]);
}

private bool defineMetaExpressionRules(ref parse.grammar.Grammar meta, MetaRuleIds ids, parse.grammar.ExprId ws) {
	if (!setRuleChoice(meta, ids.prefix, [
		parse.grammar.exprRuleRef(meta, ids.andPred),
		parse.grammar.exprRuleRef(meta, ids.notPred),
		parse.grammar.exprRuleRef(meta, ids.cutExpr),
		parse.grammar.exprRuleRef(meta, ids.captureExpr),
		parse.grammar.exprRuleRef(meta, ids.fieldExpr),
		parse.grammar.exprRuleRef(meta, ids.postfix),
	])) return false;
	if (!setRuleSeq(meta, ids.andPred, [parse.grammar.exprLiteral(meta, "&"), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;
	if (!setRuleSeq(meta, ids.notPred, [parse.grammar.exprLiteral(meta, "!"), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;
	immutable labeledMsg = seqOf(meta, [parse.grammar.exprRuleRef(meta, ids.labelName), parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.stringLit), ws, parse.grammar.exprLiteral(meta, ")")]);
	immutable cutPayload = choiceOf(meta, [labeledMsg, parse.grammar.exprRuleRef(meta, ids.stringLit), parse.grammar.exprRuleRef(meta, ids.labelName)]);
	if (!setRuleSeq(meta, ids.cutExpr, [parse.grammar.exprLiteral(meta, "^"), parse.grammar.exprOptional(meta, cutPayload), ws])) return false;
	if (!setRuleSeq(meta, ids.captureExpr, [parse.grammar.exprLiteral(meta, "$"), parse.grammar.exprRuleRef(meta, ids.ident), ws, parse.grammar.exprLiteral(meta, "="), parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, "/")), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;
	if (!setRuleSeq(meta, ids.fieldExpr, [parse.grammar.exprRuleRef(meta, ids.ident), parse.grammar.exprLiteral(meta, ":"), parse.grammar.exprNot(meta, parse.grammar.exprLiteral(meta, ":")), ws, parse.grammar.exprRuleRef(meta, ids.prefix)])) return false;

	if (!setRuleSeq(meta, ids.postfix, [parse.grammar.exprRuleRef(meta, ids.primary), parse.grammar.exprZeroOrMore(meta, parse.grammar.exprRuleRef(meta, ids.postfixOp))])) return false;
	if (!setRuleChoice(meta, ids.postfixOp, [
		parse.grammar.exprRuleRef(meta, ids.starOp),
		parse.grammar.exprRuleRef(meta, ids.plusOp),
		parse.grammar.exprRuleRef(meta, ids.optOp),
		parse.grammar.exprRuleRef(meta, ids.repeatOp),
		parse.grammar.exprRuleRef(meta, ids.recoverOp),
	])) return false;
	if (!setRuleSeq(meta, ids.starOp, [parse.grammar.exprLiteral(meta, "*"), ws])) return false;
	if (!setRuleSeq(meta, ids.plusOp, [parse.grammar.exprLiteral(meta, "+"), ws])) return false;
	if (!setRuleSeq(meta, ids.optOp, [parse.grammar.exprLiteral(meta, "?"), ws])) return false;
	immutable repeatRange = seqOf(meta, [parse.grammar.exprLiteral(meta, ","), ws, parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.repeatNum)), ws]);
	if (!setRuleSeq(meta, ids.repeatOp, [parse.grammar.exprLiteral(meta, "{"), parse.grammar.exprRuleRef(meta, ids.repeatNum), ws, parse.grammar.exprOptional(meta, repeatRange), parse.grammar.exprLiteral(meta, "}"), ws])) return false;
	if (!setRuleSeq(meta, ids.recoverOp, [parse.grammar.exprLiteral(meta, "~"), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.labelName)), parse.grammar.exprOptional(meta, parse.grammar.exprRuleRef(meta, ids.recoverBody)), ws])) return false;
	if (!setRuleSeq(meta, ids.recoverBody, [parse.grammar.exprLiteral(meta, "("), ws, parse.grammar.exprRuleRef(meta, ids.choice), parse.grammar.exprLiteral(meta, ")"), ws])) return false;
	return defineMetaPrimaryRules(meta, ids, ws);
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
	parse.grammar.setRuleDelimiter(meta, ids.ruleParams, parse.grammar.DelimiterKind.parens);
	parse.grammar.setRuleRole(meta, ids.ruleArrow, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.ruleArrow, parse.grammar.SemanticKind.operator_);
	parse.grammar.setRuleRole(meta, ids.directiveName, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.directiveName, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.repeatNum, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.repeatNum, parse.grammar.SemanticKind.number);
	parse.grammar.setRuleRole(meta, ids.builtinName, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.builtinName, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.keywordLit, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.keywordLit, parse.grammar.SemanticKind.keyword);
	parse.grammar.setRuleRole(meta, ids.caseFlag, parse.grammar.RuleRole.token);
	parse.grammar.setRuleSemantic(meta, ids.caseFlag, parse.grammar.SemanticKind.keyword);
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

private enum size_t maxTemplateParams = 8;
private enum size_t maxTemplateDepth = 16;

private struct TemplateDef {
	const(char)[] name = null;
	const(char)[][maxTemplateParams] parameters;
	size_t paramCount = 0;
	ecrs.registry.EntityId choiceEntity = ecrs.registry.invalidEntity;
	const(char)[] skipRuleName = null;
	bool useDefaultSkip = false;
	bool disableSkip = false;
}

private struct ParamBinding {
	const(char)[] name = null;
	parse.grammar.ExprId exprId = parse.grammar.invalidExpr;
}

private struct LowerContext {
	parse.grammar.Grammar* target = null;
	const(parse.grammar.CompiledGrammar)* meta = null;
	const(ecrs.context.Context)* store = null;
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity;
	MetaRuleIds ids;
	fp.dynarray.DynamicArray!TemplateDef templates;
	const(ParamBinding)[] paramBindings = null;
	size_t templateDepth = 0;
	parse.grammar.RuleId defaultSkipRule = parse.grammar.invalidRule;
	parse.grammar.RuleId activeSkipRule = parse.grammar.invalidRule;
	parse.grammar.ExprId superExpr = parse.grammar.invalidExpr;
	bool failed = false;
}

private struct RuleAttributes {
	const(char)[] actionName = null;
	const(char)[] prattTriviaRuleName = null;
	const(char)[] extendTargetRule = null;
	const(char)[] extendAnchorName = null;
	const(char)[] expectRaw = null;
	const(char)[] hookName = null;
	const(char)[] skipRuleName = null;
	const(char)[] flagName = null;
	size_t expectOffset = 0;
	parse.grammar.RuleRole role = parse.grammar.RuleRole.syntax;
	parse.grammar.SemanticKind semanticKind = parse.grammar.SemanticKind.none;
	parse.grammar.DelimiterKind delimiter = parse.grammar.DelimiterKind.none;
	parse.grammar.TopLevelPolicy topLevel = parse.grammar.TopLevelPolicy.normal;
	parse.grammar.PrattTriviaMode prattTriviaMode = parse.grammar.PrattTriviaMode.useGrammarTrivia;
	parse.grammar.OperatorKind extendFixity = parse.grammar.OperatorKind.infixLeft;
	parse.grammar.PrattAnchorKind extendAnchor = parse.grammar.PrattAnchorKind.top;
	parse.grammar.LayoutScopeKind layoutScope = parse.grammar.LayoutScopeKind.none;
	parse.grammar.FlagScopeMode flagScopeMode = parse.grammar.FlagScopeMode.none;
	bool hasRole = false;
	bool hasSemantic = false;
	bool hasDelimiter = false;
	bool hasTopLevel = false;
	bool hasAction = false;
	bool hasPratt = false;
	bool hasExtend = false;
	bool hasExpect = false;
	bool hasHook = false;
	bool hasSkip = false;
	bool skipNone = false;
	bool hasKeyword = false;
}

private struct AttrArgument {
	const(char)[] key = null;
	const(char)[] value = null;
	size_t offset = 0;
	bool isString = false;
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
	if (tag == "skipped") {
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
	} else if (tag == "keyword") {
		attributes.hasKeyword = true;
	} else if (tag == "align") {
		attributes.layoutScope = parse.grammar.LayoutScopeKind.align_;
	} else if (tag == "indent") {
		attributes.layoutScope = parse.grammar.LayoutScopeKind.indent;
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
	if (value == "ternary") return ParsedValue!(parse.grammar.OperatorKind)(parse.grammar.OperatorKind.ternary, true);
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
			const strTok = directToken(lower, pairNode, lower.ids.stringLit);
			if (strTok.text.length > 0) {
				item.value = strTok.text;
				item.offset = strTok.startByte;
				item.isString = true;
			} else {
				const valTok = directToken(lower, pairNode, lower.ids.attrValue);
				item.value = valTok.text;
				item.offset = valTok.startByte;
			}
		} else {
			const strTok = directToken(lower, child, lower.ids.stringLit);
			if (strTok.text.length > 0) {
				item.value = strTok.text;
				item.offset = strTok.startByte;
				item.isString = true;
			} else {
				const valTok = directToken(lower, child, lower.ids.attrValue);
				item.value = valTok.text;
				item.offset = valTok.startByte;
			}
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

private bool applyExtraAttribute(ref LowerContext lower, const(char)[] tag, size_t offset, const(AttrArgument)[] arguments, ref RuleAttributes attributes, ref PegLoadResult result) {
	if (tag == "expect") {
		if (arguments.length != 1 || arguments[0].key.length > 0 || !arguments[0].isString) {
			failLower(lower, result, offset, "expected quoted string in `@expect(\"...\")`");
			return false;
		}
		attributes.expectRaw = arguments[0].value;
		attributes.expectOffset = arguments[0].offset;
		attributes.hasExpect = true;
		return true;
	}
	if (tag == "hook") {
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString || arguments[0].value.length == 0) {
			failLower(lower, result, offset, "expected `@hook(name)` identifier argument");
			return false;
		}
		attributes.hookName = arguments[0].value;
		attributes.hasHook = true;
		return true;
	}
	if (tag == "skip") {
		if (arguments.length == 0) {
			attributes.hasSkip = true;
			attributes.skipNone = false;
			attributes.skipRuleName = null;
			return true;
		}
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString || arguments[0].value.length == 0) {
			failLower(lower, result, offset, "expected `@skip`, `@skip(rule)`, or `@skip(none)`");
			return false;
		}
		attributes.hasSkip = true;
		attributes.skipNone = arguments[0].value == "none";
		attributes.skipRuleName = attributes.skipNone ? null : arguments[0].value;
		return true;
	}
	if (tag == "with" || tag == "without") {
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString || arguments[0].value.length == 0) {
			failLower(lower, result, offset, "expected flag name in `@with(flag)` / `@without(flag)`");
			return false;
		}
		attributes.flagName = arguments[0].value;
		attributes.flagScopeMode = tag == "with" ? parse.grammar.FlagScopeMode.enable : parse.grammar.FlagScopeMode.disable;
		return true;
	}
	return false;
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
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString) {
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
		if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString || arguments[0].value.length == 0) {
			failLower(lower, result, offset, "expected `@action(name)` annotation argument");
			return false;
		}
		attributes.actionName = arguments[0].value;
		attributes.hasAction = true;
		return true;
	}
	if (tag == "pratt") return applyPrattAttribute(lower, offset, arguments, attributes, result);
	if (tag == "extend") return applyExtendAttribute(lower, offset, arguments, attributes, result);
	if (tag == "expect" || tag == "hook" || tag == "skip" || tag == "with" || tag == "without")
		return applyExtraAttribute(lower, tag, offset, arguments, attributes, result);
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
	else if (attributes.hasKeyword) parse.grammar.setRuleSemantic(*lower.target, ruleId, parse.grammar.SemanticKind.keyword);
	if (attributes.hasDelimiter) parse.grammar.setRuleDelimiter(*lower.target, ruleId, attributes.delimiter);
	if (attributes.hasTopLevel) parse.grammar.setRuleTopLevel(*lower.target, ruleId, attributes.topLevel);
	if (attributes.layoutScope != parse.grammar.LayoutScopeKind.none)
		parse.grammar.setRuleLayoutScope(*lower.target, ruleId, attributes.layoutScope);
	if (attributes.flagScopeMode != parse.grammar.FlagScopeMode.none) {
		immutable flagId = parse.grammar.internFlag(*lower.target, attributes.flagName);
		if (flagId == parse.grammar.invalidFlag) {
			failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "allocation refused while interning mode flag");
			return false;
		}
		parse.grammar.setRuleFlagScope(*lower.target, ruleId, flagId, attributes.flagScopeMode);
	}
	if (attributes.hasExpect) {
		fp.string.String decodedExpect;
		scope(exit) fp.string.free(decodedExpect);
		if (!decodeStringLiteral(lower, attributes.expectRaw, attributes.expectOffset, decodedExpect, result))
			return false;
		if (!parse.grammar.setRuleExpect(*lower.target, ruleId, fp.string.slice(decodedExpect))) {
			failLower(lower, result, attributes.expectOffset, "allocation refused while storing `@expect` label");
			return false;
		}
	}
	if (attributes.hasHook) {
		if (!parse.grammar.setRuleHookName(*lower.target, ruleId, attributes.hookName)) {
			failLower(lower, result, parse.cst.spanOf(*lower.store, entity).startByte, "allocation refused while storing `@hook` name");
			return false;
		}
	}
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
	const arrowText = lower.ids.ruleArrow != parse.grammar.invalidRule ? directToken(lower, armEntity, lower.ids.ruleArrow).text : "<-";
	if (arrowText != "<-") {
		failLower(lower, result, offset, "Pratt operator arms must use `<-`");
		return false;
	}
	immutable savedSkip = lower.activeSkipRule;
	scope(exit) lower.activeSkipRule = savedSkip;
	if (!resolveAndActivateSkip(lower, armAttrs, offset, result)) return false;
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

private ParsedValue!size_t parseDecimalUint(const(char)[] text) {
	if (text.length == 0) return ParsedValue!size_t.init;
	size_t value = 0;
	foreach (character; text) {
		if (character < '0' || character > '9') return ParsedValue!size_t.init;
		if (value > (size_t.max - 9) / 10) return ParsedValue!size_t.init;
		value = value * 10 + cast(size_t)(character - '0');
	}
	return ParsedValue!size_t(value, true);
}

private bool lowerIndentPolicyDirective(ref LowerContext lower, size_t offset, const(AttrArgument)[] arguments, ref PegLoadResult result) {
	if (arguments.length == 0) {
		failLower(lower, result, offset, "expected `tabs:` or `width:` arguments in `@indent_policy(...)`");
		return false;
	}
	auto policy = lower.target.indentPolicy;
	foreach (argument; arguments) {
		if (argument.isString || argument.key.length == 0) {
			failLower(lower, result, offset, "expected `key: value` arguments in `@indent_policy(...)`");
			return false;
		}
		if (argument.key == "tabs") {
			if (argument.value == "spaces") policy.tabs = parse.grammar.TabPolicy.spaces;
			else if (argument.value == "tabstop") policy.tabs = parse.grammar.TabPolicy.tabstop;
			else if (argument.value == "reject") policy.tabs = parse.grammar.TabPolicy.reject;
			else {
				failLower(lower, result, offset, "expected `spaces`, `tabstop`, or `reject` for `@indent_policy(tabs: ...)`");
				return false;
			}
		} else if (argument.key == "width") {
			immutable parsed = parseDecimalUint(argument.value);
			if (!parsed.ok || parsed.value == 0 || parsed.value > 32) {
				failLower(lower, result, offset, "expected tab width between 1 and 32 in `@indent_policy(width: ...)`");
				return false;
			}
			policy.tabWidth = cast(ubyte) parsed.value;
		} else {
			failLower(lower, result, offset, "unknown key in `@indent_policy(...)` (expected `tabs` or `width`)");
			return false;
		}
	}
	parse.grammar.setIndentPolicy(*lower.target, policy);
	return true;
}

private bool lowerDirective(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	const name = directToken(lower, entity, lower.ids.directiveName).text;
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;
	immutable argsEntity = findChildByRule(*lower.store, entity, lower.ids.attrArgs);
	if (name.length == 0 || argsEntity == ecrs.registry.invalidEntity) {
		failLower(lower, result, offset, "malformed top-level directive");
		return false;
	}
	const collected = collectAttrArgs(lower, argsEntity);
	if (!collected.ok) {
		failLower(lower, result, offset, "too many arguments in top-level directive");
		return false;
	}
	const arguments = collected.items[0 .. collected.count];
	if (name == "indent_policy") return lowerIndentPolicyDirective(lower, offset, arguments, result);
	if (arguments.length != 1 || arguments[0].key.length > 0 || arguments[0].isString || arguments[0].value.length == 0) {
		failLower(lower, result, offset, "expected single rule name argument in top-level directive");
		return false;
	}
	if (name == "word") {
		immutable ruleId = parse.grammar.addRule(*lower.target, arguments[0].value);
		if (ruleId == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "allocation refused while registering `@word` rule");
			return false;
		}
		parse.grammar.setWordContinueRule(*lower.target, ruleId);
		return true;
	}
	if (name == "default_skip") {
		if (arguments[0].value == "none") {
			lower.defaultSkipRule = parse.grammar.invalidRule;
			lower.target.defaultSkipRule = parse.grammar.invalidRule;
			return true;
		}
		immutable ruleId = parse.grammar.addRule(*lower.target, arguments[0].value);
		if (ruleId == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "allocation refused while registering `@default_skip` rule");
			return false;
		}
		lower.defaultSkipRule = ruleId;
		lower.target.defaultSkipRule = ruleId;
		return true;
	}
	failLower(lower, result, offset, "unknown top-level directive");
	return false;
}

private bool registerTemplateDef(ref LowerContext lower, ecrs.registry.EntityId entity, ecrs.registry.EntityId paramsEntity, ref PegLoadResult result) @trusted {
	TemplateDef tmpl;
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;
	tmpl.name = directToken(lower, entity, lower.ids.ident).text;
	RuleAttributes attributes;
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		immutable childRule = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (childRule == lower.ids.attribute) {
			if (!applyAttribute(lower, child, attributes, result)) return false;
		} else if (childRule == lower.ids.choice) {
			tmpl.choiceEntity = child;
		}
	}
	const arrowText = lower.ids.ruleArrow != parse.grammar.invalidRule ? directToken(lower, entity, lower.ids.ruleArrow).text : "<-";
	if (arrowText != "<-") {
		failLower(lower, result, offset, "parameterized template rules must use `<-`");
		return false;
	}
	if (tmpl.name.length == 0 || tmpl.choiceEntity == ecrs.registry.invalidEntity) {
		failLower(lower, result, offset, "malformed parameterized template rule");
		return false;
	}
	for (size_t occ = 0; ; ++occ) {
		immutable tokIdx = parse.cst.findDirectTokenByRule(*lower.store, lower.root, paramsEntity, lower.ids.ident, occ);
		if (tokIdx == fp.pointer.notFound) break;
		if (tmpl.paramCount >= maxTemplateParams) {
			failLower(lower, result, offset, "template rule exceeds maximum parameter count");
			return false;
		}
		immutable entry = parse.cst.documentTokensOf(*lower.store, lower.root)[tokIdx];
		tmpl.parameters[tmpl.paramCount++] = parse.cst.tokenTextOf(*lower.store, lower.root, entry);
	}
	if (tmpl.paramCount == 0) {
		failLower(lower, result, offset, "template rule requires at least one parameter");
		return false;
	}
	if (attributes.hasSkip) {
		tmpl.disableSkip = attributes.skipNone;
		tmpl.skipRuleName = attributes.skipRuleName;
		tmpl.useDefaultSkip = !attributes.skipNone && attributes.skipRuleName.length == 0;
	}
	foreach (i; 0 .. fp.dynarray.size(lower.templates)) {
		if (lower.templates[i].name == tmpl.name) {
			lower.templates[i] = tmpl;
			return true;
		}
	}
	if (!fp.dynarray.pushBack(lower.templates, tmpl)) {
		failLower(lower, result, offset, "allocation refused while storing template rule");
		return false;
	}
	return true;
}

private bool prescanPegTopLevel(ref LowerContext lower, ref size_t directivesLoaded, ref PegLoadResult result) @trusted {
	foreach (child; parse.cst.childrenOf(*lower.store, lower.root)) {
		immutable ruleId = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (lower.ids.directive != parse.grammar.invalidRule && ruleId == lower.ids.directive) {
			if (!lowerDirective(lower, child, result)) return false;
			++directivesLoaded;
			continue;
		}
		if (ruleId != lower.ids.ruleDef) continue;
		immutable paramsEntity = lower.ids.ruleParams != parse.grammar.invalidRule
			? findChildByRule(*lower.store, child, lower.ids.ruleParams) : ecrs.registry.invalidEntity;
		if (paramsEntity != ecrs.registry.invalidEntity) {
			if (!registerTemplateDef(lower, child, paramsEntity, result)) return false;
			continue;
		}
		if (lower.target.triviaRule == parse.grammar.invalidRule) {
			foreach (attributeEntity; parse.cst.childrenOf(*lower.store, child)) {
				if (parse.cst.syntaxNodeOf(*lower.store, attributeEntity).ruleId == lower.ids.attribute && directToken(lower, attributeEntity, lower.ids.attrName).text == "skipped") {
					const name = directToken(lower, child, lower.ids.ident).text;
					if (name.length > 0) {
						immutable triviaId = parse.grammar.addRule(*lower.target, name);
						if (triviaId != parse.grammar.invalidRule)
							parse.grammar.setTriviaRule(*lower.target, triviaId);
					}
					break;
				}
			}
		}
	}
	return true;
}

private bool resolveAndActivateSkip(ref LowerContext lower, ref const RuleAttributes attributes, size_t offset, ref PegLoadResult result) @trusted {
	if (attributes.hasSkip) {
		if (attributes.skipNone) {
			lower.activeSkipRule = parse.grammar.invalidRule;
			return true;
		}
		if (attributes.skipRuleName.length == 0) {
			immutable resolved = lower.defaultSkipRule != parse.grammar.invalidRule ? lower.defaultSkipRule : lower.target.triviaRule;
			if (resolved == parse.grammar.invalidRule) {
				failLower(lower, result, offset, "`@skip` requires an active `@skipped` or `@default_skip` rule");
				return false;
			}
			lower.activeSkipRule = resolved;
			return true;
		}
		immutable skipId = parse.grammar.addRule(*lower.target, attributes.skipRuleName);
		if (skipId == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "allocation refused while resolving `@skip` rule");
			return false;
		}
		lower.activeSkipRule = skipId;
		return true;
	}
	if (lower.defaultSkipRule != parse.grammar.invalidRule && attributes.role != parse.grammar.RuleRole.token && attributes.role != parse.grammar.RuleRole.trivia)
		lower.activeSkipRule = lower.defaultSkipRule;
	else
		lower.activeSkipRule = parse.grammar.invalidRule;
	return true;
}

private parse.grammar.ExprId buildWordBoundaryNot(ref LowerContext lower, size_t offset, ref PegLoadResult result) @trusted {
	parse.grammar.ExprId contExpr = parse.grammar.invalidExpr;
	if (lower.target.wordContinueRule != parse.grammar.invalidRule) {
		contExpr = parse.grammar.exprRuleRef(*lower.target, lower.target.wordContinueRule);
	} else {
		static immutable uint[2][4] defaultWord = [['0', '9'], ['A', 'Z'], ['_', '_'], ['a', 'z']];
		contExpr = parse.grammar.exprCharClass(*lower.target, defaultWord[]);
	}
	if (contExpr == parse.grammar.invalidExpr) {
		failLower(lower, result, offset, "allocation refused");
		return parse.grammar.invalidExpr;
	}
	immutable boundary = parse.grammar.exprNot(*lower.target, contExpr);
	if (boundary == parse.grammar.invalidExpr) failLower(lower, result, offset, "allocation refused");
	return boundary;
}

private bool registerKeywordLiterals(ref LowerContext lower, parse.grammar.ExprId exprId, size_t offset, ref PegLoadResult result) @trusted {
	const node = lower.target.expressions[exprId];
	if (node.kind == parse.grammar.ExprKind.literal) {
		const text = fp.string.slice(lower.target.literals[node.first]);
		if (!parse.grammar.addReservedKeyword(*lower.target, text)) {
			failLower(lower, result, offset, "allocation refused while registering reserved keyword");
			return false;
		}
		return true;
	}
	if (node.kind == parse.grammar.ExprKind.choice) {
		foreach (i; 0 .. node.second) {
			const alt = lower.target.expressions[lower.target.children[node.first + i]];
			if (alt.kind == parse.grammar.ExprKind.literal) {
				const text = fp.string.slice(lower.target.literals[alt.first]);
				if (!parse.grammar.addReservedKeyword(*lower.target, text)) {
					failLower(lower, result, offset, "allocation refused while registering reserved keyword");
					return false;
				}
			}
		}
	}
	return true;
}

private bool finalizeRuleBody(ref LowerContext lower, parse.grammar.RuleId ruleId, const(char)[] ruleName, ref const RuleAttributes attributes, const(char)[] arrowText, ecrs.registry.EntityId entity, parse.grammar.ExprId prevBody, parse.grammar.ExprId bodyExpr, size_t offset, ref PegLoadResult result) @trusted {
	if (attributes.hasKeyword) {
		if (!registerKeywordLiterals(lower, bodyExpr, offset, result)) return false;
		immutable boundary = buildWordBoundaryNot(lower, offset, result);
		if (boundary == parse.grammar.invalidExpr) return false;
		immutable parse.grammar.ExprId[2] kwSeq = [bodyExpr, boundary];
		bodyExpr = parse.grammar.exprSequence(*lower.target, kwSeq[]);
		if (bodyExpr == parse.grammar.invalidExpr) {
			failLower(lower, result, offset, "allocation refused");
			return false;
		}
	}
	if (attributes.hasPratt)
		return lowerPrattRule(lower, ruleId, ruleName, attributes, entity, bodyExpr, result);
	if ((arrowText == "/=" || arrowText == "=/") && prevBody != parse.grammar.invalidExpr) {
		immutable parse.grammar.ExprId[2] pair = arrowText == "/=" ? [prevBody, bodyExpr] : [bodyExpr, prevBody];
		bodyExpr = parse.grammar.exprChoice(*lower.target, pair[]);
		if (bodyExpr == parse.grammar.invalidExpr) {
			failLower(lower, result, offset, "allocation refused");
			return false;
		}
	}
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

private bool lowerRuleDef(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	RuleAttributes attributes;
	const(char)[] ruleName = directToken(lower, entity, lower.ids.ident).text;
	const(char)[] arrowText = lower.ids.ruleArrow != parse.grammar.invalidRule ? directToken(lower, entity, lower.ids.ruleArrow).text : "<-";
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

	immutable prevBody = lower.target.rules[ruleId].bodyExpr;
	immutable savedSkip = lower.activeSkipRule;
	immutable savedSuper = lower.superExpr;
	scope(exit) {
		lower.activeSkipRule = savedSkip;
		lower.superExpr = savedSuper;
	}
	lower.superExpr = prevBody;
	if (!resolveAndActivateSkip(lower, attributes, offset, result)) return false;

	immutable bodyExpr = lowerChoice(lower, choiceEntity, result, 0);
	if (lower.failed || bodyExpr == parse.grammar.invalidExpr) return false;
	return finalizeRuleBody(lower, ruleId, ruleName, attributes, arrowText, entity, prevBody, bodyExpr, offset, result);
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

private bool isSkipSuppressorAfter(ref const parse.grammar.Grammar grammar, parse.grammar.ExprId exprId) @trusted {
	immutable kind = grammar.expressions[exprId].kind;
	return kind == parse.grammar.ExprKind.layoutOp || kind == parse.grammar.ExprKind.andPredicate || kind == parse.grammar.ExprKind.notPredicate;
}

private bool isSkipSuppressorBefore(ref const parse.grammar.Grammar grammar, parse.grammar.ExprId exprId) @trusted {
	immutable kind = grammar.expressions[exprId].kind;
	return kind == parse.grammar.ExprKind.cut || kind == parse.grammar.ExprKind.failMessage;
}

private parse.grammar.ExprId makeActiveSkipExpr(ref LowerContext lower, ref PegLoadResult result) @trusted {
	immutable skipRef = parse.grammar.exprRuleRef(*lower.target, lower.activeSkipRule);
	if (skipRef == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
	return skipRef;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerSequence(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) items;
	scope(exit) fp.dynarray.free(items);
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, child).ruleId != lower.ids.prefix) continue;
		immutable item = lowerPrefix(lower, child, result, depth + 1);
		if (lower.failed || item == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		if (lower.activeSkipRule != parse.grammar.invalidRule && fp.dynarray.size(items) > 0) {
			immutable previous = items[fp.dynarray.size(items) - 1];
			if (!isSkipSuppressorAfter(*lower.target, previous) && !isSkipSuppressorBefore(*lower.target, item)) {
				immutable skipRef = makeActiveSkipExpr(lower, result);
				if (skipRef == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
				if (!fp.dynarray.pushBack(items, skipRef)) {
					failLower(lower, result, 0, "allocation refused");
					return parse.grammar.invalidExpr;
				}
			}
		}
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
		if (ruleId == lower.ids.captureExpr) {
			const slotName = directToken(lower, child, lower.ids.ident).text;
			immutable slotId = parse.grammar.internCaptureSlot(*lower.target, slotName);
			if (slotId == parse.grammar.invalidCaptureSlot) {
				failLower(lower, result, parse.cst.spanOf(*lower.store, child).startByte, "capture slot limit exceeded or allocation refused");
				return parse.grammar.invalidExpr;
			}
			immutable inner = lowerPrefix(lower, findChildByRule(*lower.store, child, lower.ids.prefix), result, depth + 1);
			if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
			immutable created = parse.grammar.exprCapture(*lower.target, inner, slotId, parse.grammar.CaptureScopeKind.local);
			if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return created;
		}
		if (ruleId == lower.ids.fieldExpr) {
			const fieldName = directToken(lower, child, lower.ids.ident).text;
			immutable fieldId = parse.grammar.internField(*lower.target, fieldName);
			if (fieldId == parse.grammar.invalidField) {
				failLower(lower, result, parse.cst.spanOf(*lower.store, child).startByte, "field limit exceeded or allocation refused");
				return parse.grammar.invalidExpr;
			}
			immutable inner = lowerPrefix(lower, findChildByRule(*lower.store, child, lower.ids.prefix), result, depth + 1);
			if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
			immutable created = parse.grammar.exprField(*lower.target, inner, fieldId);
			if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return created;
		}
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
	const msgTok = directToken(lower, entity, lower.ids.stringLit);
	if (msgTok.text.length > 0) {
		fp.string.String decoded;
		scope(exit) fp.string.free(decoded);
		if (!decodeStringLiteral(lower, msgTok.text, msgTok.startByte, decoded, result))
			return parse.grammar.invalidExpr;
		immutable created = parse.grammar.exprFailMessage(*lower.target, fp.string.slice(decoded), label);
		if (created == parse.grammar.invalidExpr) failLower(lower, result, msgTok.startByte, "allocation refused");
		return created;
	}
	immutable created = parse.grammar.exprCut(*lower.target, label);
	if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
	return created;
}

private parse.grammar.ExprId buildSkippedStar(ref LowerContext lower, parse.grammar.ExprId item, bool requireOne, ref PegLoadResult result) @trusted {
	if (lower.activeSkipRule == parse.grammar.invalidRule)
		return requireOne ? parse.grammar.exprOneOrMore(*lower.target, item) : parse.grammar.exprZeroOrMore(*lower.target, item);
	immutable skipRef = makeActiveSkipExpr(lower, result);
	if (skipRef == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	immutable step = seqOf(*lower.target, [skipRef, item]);
	immutable tail = step == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprZeroOrMore(*lower.target, step);
	immutable onePlus = tail == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : seqOf(*lower.target, [item, tail]);
	if (onePlus == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	return requireOne ? onePlus : parse.grammar.exprOptional(*lower.target, onePlus);
}

private parse.grammar.ExprId lowerRepeatOp(ref LowerContext lower, ecrs.registry.EntityId opEntity, parse.grammar.ExprId item, ref PegLoadResult result) @trusted {
	immutable offset = parse.cst.spanOf(*lower.store, opEntity).startByte;
	immutable firstTok = parse.cst.findDirectTokenByRule(*lower.store, lower.root, opEntity, lower.ids.repeatNum, 0);
	if (firstTok == fp.pointer.notFound) {
		failLower(lower, result, offset, "malformed repetition count `{...}`");
		return parse.grammar.invalidExpr;
	}
	const minText = parse.cst.tokenTextOf(*lower.store, lower.root, parse.cst.documentTokensOf(*lower.store, lower.root)[firstTok]);
	immutable minParsed = parseDecimalUint(minText);
	if (!minParsed.ok || minParsed.value > parse.grammar.maxRepetitionCount) {
		failLower(lower, result, offset, "repetition lower bound exceeds limit");
		return parse.grammar.invalidExpr;
	}
	const rawText = parse.cst.textOf(*lower.store, lower.root, opEntity);
	immutable hasComma = fp.string.contains(rawText, ",", 0);
	immutable secondTok = parse.cst.findDirectTokenByRule(*lower.store, lower.root, opEntity, lower.ids.repeatNum, 1);
	immutable openEnded = hasComma && secondTok == fp.pointer.notFound;
	size_t maxCount = minParsed.value;
	if (secondTok != fp.pointer.notFound) {
		const maxText = parse.cst.tokenTextOf(*lower.store, lower.root, parse.cst.documentTokensOf(*lower.store, lower.root)[secondTok]);
		immutable maxParsed = parseDecimalUint(maxText);
		if (!maxParsed.ok || maxParsed.value > parse.grammar.maxRepetitionCount || maxParsed.value < minParsed.value) {
			failLower(lower, result, offset, "invalid repetition upper bound in `{m,n}`");
			return parse.grammar.invalidExpr;
		}
		maxCount = maxParsed.value;
	}
	if (minParsed.value == 0 && openEnded) return buildSkippedStar(lower, item, false, result);
	if (minParsed.value == 0 && maxCount == 0) return parse.grammar.exprEmpty(*lower.target);
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) parts;
	scope(exit) fp.dynarray.free(parts);
	immutable useSkip = lower.activeSkipRule != parse.grammar.invalidRule;
	foreach (k; 0 .. minParsed.value) {
		if (useSkip && k > 0 && !fp.dynarray.pushBack(parts, makeActiveSkipExpr(lower, result))) return parse.grammar.invalidExpr;
		if (!fp.dynarray.pushBack(parts, item)) return parse.grammar.invalidExpr;
	}
	if (openEnded) {
		immutable step = useSkip ? seqOf(*lower.target, [makeActiveSkipExpr(lower, result), item]) : item;
		immutable tail = step == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprZeroOrMore(*lower.target, step);
		if (tail == parse.grammar.invalidExpr || !fp.dynarray.pushBack(parts, tail)) return parse.grammar.invalidExpr;
	} else if (maxCount > minParsed.value) {
		parse.grammar.ExprId optChain = parse.grammar.invalidExpr;
		foreach_reverse (k; minParsed.value .. maxCount) {
			immutable unit = (useSkip && k > 0) ? seqOf(*lower.target, [makeActiveSkipExpr(lower, result), item]) : item;
			immutable combined = optChain == parse.grammar.invalidExpr ? unit : seqOf(*lower.target, [unit, optChain]);
			optChain = combined == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprOptional(*lower.target, combined);
			if (optChain == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		}
		if (!fp.dynarray.pushBack(parts, optChain)) return parse.grammar.invalidExpr;
	}
	return parse.grammar.exprSequence(*lower.target, fp.dynarray.slice(parts));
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
		if (opRule == lower.ids.starOp) current = buildSkippedStar(lower, current, false, result);
		else if (opRule == lower.ids.plusOp) current = buildSkippedStar(lower, current, true, result);
		else if (opRule == lower.ids.optOp) current = parse.grammar.exprOptional(*lower.target, current);
		else if (opRule == lower.ids.repeatOp) current = lowerRepeatOp(lower, opEntity, current, result);
		else if (opRule == lower.ids.recoverOp) current = lowerRecover(lower, opEntity, current, result, depth + 1);
		if (lower.failed || current == parse.grammar.invalidExpr) {
			if (!lower.failed) failLower(lower, result, 0, "allocation refused");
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

private ecrs.registry.EntityId extractBarePrimaryFromChoice(ref const LowerContext lower, ecrs.registry.EntityId choiceEnt) @trusted {
	if (choiceEnt == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;
	const seqKids = parse.cst.childrenOf(*lower.store, choiceEnt);
	if (seqKids.length != 1) return ecrs.registry.invalidEntity;
	const prefKids = parse.cst.childrenOf(*lower.store, seqKids[0]);
	if (prefKids.length != 1) return ecrs.registry.invalidEntity;
	immutable postEnt = findChildByRule(*lower.store, prefKids[0], lower.ids.postfix);
	if (postEnt == ecrs.registry.invalidEntity || parse.cst.childrenOf(*lower.store, postEnt).length != 1) return ecrs.registry.invalidEntity;
	return findChildByRule(*lower.store, postEnt, lower.ids.primary);
}

private const(char)[] extractBareIdentFromChoice(ref const LowerContext lower, ecrs.registry.EntityId choiceEnt) @trusted {
	immutable primEnt = extractBarePrimaryFromChoice(lower, choiceEnt);
	if (primEnt == ecrs.registry.invalidEntity) return null;
	immutable refEnt = findChildByRule(*lower.store, primEnt, lower.ids.ruleRef);
	if (refEnt == ecrs.registry.invalidEntity) return null;
	return directToken(lower, refEnt, lower.ids.ident).text;
}

private const(char)[] extractBareSlotFromChoice(ref const LowerContext lower, ecrs.registry.EntityId choiceEnt) @trusted {
	immutable primEnt = extractBarePrimaryFromChoice(lower, choiceEnt);
	if (primEnt == ecrs.registry.invalidEntity) return null;
	immutable backrefEnt = findChildByRule(*lower.store, primEnt, lower.ids.backrefTerm);
	if (backrefEnt == ecrs.registry.invalidEntity) return null;
	const rawText = parse.cst.textOf(*lower.store, lower.root, backrefEnt);
	if (!fp.string.startsWith(rawText, "$")) return null;
	return directToken(lower, backrefEnt, lower.ids.ident).text;
}

private parse.grammar.ExprId lowerZeroArgBuiltin(ref LowerContext lower, const(char)[] name, size_t offset, ref PegLoadResult result) @trusted {
	if (name == "never") return parse.grammar.exprNever(*lower.target);
	if (name == "reserved") return parse.grammar.exprReservedWord(*lower.target);
	if (name == "super") {
		if (lower.superExpr == parse.grammar.invalidExpr) {
			failLower(lower, result, offset, "`<super>` used in rule with no prior definition");
			return parse.grammar.invalidExpr;
		}
		return lower.superExpr;
	}
	if (name == "sol") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.sol);
	if (name == "same") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.checkSame);
	if (name == "more" || name == "gt") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.checkMore);
	if (name == "ge") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.checkGe);
	if (name == "dedent" || name == "lt") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.checkLt);
	if (name == "align") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.alignCol);
	if (name == "indent") return parse.grammar.exprLayoutOp(*lower.target, parse.grammar.LayoutOpKind.indentMore);
	failLower(lower, result, offset, "unknown zero-argument `<...>` built-in");
	return parse.grammar.invalidExpr;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerOneArgBuiltin(ref LowerContext lower, const(char)[] name, ecrs.registry.EntityId arg0, size_t offset, ref PegLoadResult result, size_t depth) @trusted {
	if (name == "if" || name == "unless" || name == "hook") {
		const identName = extractBareIdentFromChoice(lower, arg0);
		if (identName.length == 0) {
			failLower(lower, result, offset, "expected identifier argument in `<if>` / `<unless>` / `<hook>`");
			return parse.grammar.invalidExpr;
		}
		if (name == "hook") return parse.grammar.exprNamedHook(*lower.target, identName);
		immutable flagId = parse.grammar.internFlag(*lower.target, identName);
		if (flagId == parse.grammar.invalidFlag) return parse.grammar.invalidExpr;
		immutable operation = name == "if" ? parse.grammar.LayoutOpKind.checkFlag : parse.grammar.LayoutOpKind.checkNotFlag;
		return parse.grammar.exprLayoutOp(*lower.target, operation, flagId);
	}
	if (arg0 == ecrs.registry.invalidEntity || parse.cst.syntaxNodeOf(*lower.store, arg0).byteLength == 0) {
		failLower(lower, result, offset, "expected non-empty expression argument in `<...>` built-in");
		return parse.grammar.invalidExpr;
	}
	immutable inner = lowerChoice(lower, arg0, result, depth + 1);
	if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	if (name == "scope") return parse.grammar.exprContextScope(*lower.target, inner);
	if (name == "align" || name == "indent") {
		immutable operation = name == "align" ? parse.grammar.LayoutOpKind.alignCol : parse.grammar.LayoutOpKind.indentMore;
		immutable opExpr = parse.grammar.exprLayoutOp(*lower.target, operation);
		immutable body = opExpr == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : seqOf(*lower.target, [opExpr, inner]);
		return body == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprContextScope(*lower.target, body);
	}
	if (name == "until" || name == "sync") {
		immutable step = seqOf(*lower.target, [parse.grammar.exprNot(*lower.target, inner), parse.grammar.exprAnyChar(*lower.target)]);
		immutable loop = step == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprZeroOrMore(*lower.target, step);
		if (name == "until" || loop == parse.grammar.invalidExpr) return loop;
		immutable stopOpt = parse.grammar.exprOptional(*lower.target, inner);
		return stopOpt == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : seqOf(*lower.target, [loop, stopOpt]);
	}
	failLower(lower, result, offset, "unknown one-argument `<...>` built-in");
	return parse.grammar.invalidExpr;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerTwoArgBuiltin(ref LowerContext lower, const(char)[] name, ecrs.registry.EntityId arg0, ecrs.registry.EntityId arg1, size_t offset, ref PegLoadResult result, size_t depth) @trusted {
	if (arg1 == ecrs.registry.invalidEntity || parse.cst.syntaxNodeOf(*lower.store, arg1).byteLength == 0) {
		failLower(lower, result, offset, "expected non-empty expression as second argument in `<...>` built-in");
		return parse.grammar.invalidExpr;
	}
	if (name == "push") {
		const slotName = extractBareSlotFromChoice(lower, arg0);
		if (slotName.length == 0) {
			failLower(lower, result, offset, "expected `$slot` as first argument of `<push($slot, expr)>`");
			return parse.grammar.invalidExpr;
		}
		immutable slotId = parse.grammar.internCaptureSlot(*lower.target, slotName);
		if (slotId == parse.grammar.invalidCaptureSlot) return parse.grammar.invalidExpr;
		immutable inner = lowerChoice(lower, arg1, result, depth + 1);
		if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		return parse.grammar.exprCapture(*lower.target, inner, slotId, parse.grammar.CaptureScopeKind.dynamic);
	}
	if (name == "with" || name == "without") {
		const flagName = extractBareIdentFromChoice(lower, arg0);
		if (flagName.length == 0) {
			failLower(lower, result, offset, "expected flag name as first argument of `<with(flag, expr)>`");
			return parse.grammar.invalidExpr;
		}
		immutable flagId = parse.grammar.internFlag(*lower.target, flagName);
		if (flagId == parse.grammar.invalidFlag) return parse.grammar.invalidExpr;
		immutable inner = lowerChoice(lower, arg1, result, depth + 1);
		if (lower.failed || inner == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		immutable operation = name == "with" ? parse.grammar.LayoutOpKind.setFlag : parse.grammar.LayoutOpKind.clearFlag;
		immutable opExpr = parse.grammar.exprLayoutOp(*lower.target, operation, flagId);
		immutable body = opExpr == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : seqOf(*lower.target, [opExpr, inner]);
		return body == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : parse.grammar.exprContextScope(*lower.target, body);
	}
	failLower(lower, result, offset, "unknown two-argument `<...>` built-in");
	return parse.grammar.invalidExpr;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerBuiltinExpr(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	const name = directToken(lower, entity, lower.ids.builtinName).text;
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;
	immutable listEnt = findChildByRule(*lower.store, entity, lower.ids.builtinArgList);
	ecrs.registry.EntityId[3] arguments;
	size_t argCount = 0;
	if (listEnt != ecrs.registry.invalidEntity) {
		foreach (argChild; parse.cst.childrenOf(*lower.store, listEnt)) {
			if (parse.cst.syntaxNodeOf(*lower.store, argChild).ruleId != lower.ids.choice) continue;
			if (argCount >= arguments.length) {
				failLower(lower, result, offset, "too many arguments in `<...>` built-in");
				return parse.grammar.invalidExpr;
			}
			arguments[argCount++] = argChild;
		}
	}
	parse.grammar.ExprId created = parse.grammar.invalidExpr;
	if (argCount == 0) created = lowerZeroArgBuiltin(lower, name, offset, result);
	else if (argCount == 1) created = lowerOneArgBuiltin(lower, name, arguments[0], offset, result, depth);
	else if (argCount == 2) created = lowerTwoArgBuiltin(lower, name, arguments[0], arguments[1], offset, result, depth);
	else failLower(lower, result, offset, "too many arguments in `<...>` built-in");
	if (!lower.failed && created == parse.grammar.invalidExpr) failLower(lower, result, offset, "allocation refused");
	return created;
}

// bounded: depth is capped at `maxPegDepth` and `maxTemplateDepth`
private parse.grammar.ExprId lowerTemplateCall(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	immutable offset = parse.cst.spanOf(*lower.store, entity).startByte;
	if (lower.templateDepth >= maxTemplateDepth) {
		failLower(lower, result, offset, "parameterized template rule recursion exceeds limit");
		return parse.grammar.invalidExpr;
	}
	const name = directToken(lower, entity, lower.ids.ident).text;
	const(TemplateDef)* tmpl = null;
	foreach (i; 0 .. fp.dynarray.size(lower.templates)) {
		if (lower.templates[i].name == name) {
			tmpl = &lower.templates[i];
			break;
		}
	}
	if (tmpl is null) {
		failLower(lower, result, offset, "call to undefined parameterized template rule");
		return parse.grammar.invalidExpr;
	}
	ParamBinding[maxTemplateParams] newBindings;
	size_t argCount = 0;
	foreach (argChild; parse.cst.childrenOf(*lower.store, entity)) {
		if (parse.cst.syntaxNodeOf(*lower.store, argChild).ruleId != lower.ids.choice) continue;
		if (argCount >= maxTemplateParams) {
			failLower(lower, result, offset, "template call exceeds argument limit");
			return parse.grammar.invalidExpr;
		}
		immutable argExpr = lowerChoice(lower, argChild, result, depth + 1);
		if (lower.failed || argExpr == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
		newBindings[argCount].exprId = argExpr;
		++argCount;
	}
	if (argCount != tmpl.paramCount) {
		failLower(lower, result, offset, "wrong number of arguments in template rule call");
		return parse.grammar.invalidExpr;
	}
	foreach (i; 0 .. argCount) newBindings[i].name = tmpl.parameters[i];

	const savedBindings = lower.paramBindings;
	immutable savedSkip = lower.activeSkipRule;
	immutable savedDepth = lower.templateDepth;
	scope(exit) {
		lower.paramBindings = savedBindings;
		lower.activeSkipRule = savedSkip;
		lower.templateDepth = savedDepth;
	}
	lower.paramBindings = newBindings[0 .. argCount];
	lower.templateDepth = savedDepth + 1;
	if (tmpl.disableSkip) {
		lower.activeSkipRule = parse.grammar.invalidRule;
	} else if (tmpl.skipRuleName.length > 0) {
		lower.activeSkipRule = parse.grammar.addRule(*lower.target, tmpl.skipRuleName);
	} else if (tmpl.useDefaultSkip) {
		lower.activeSkipRule = lower.defaultSkipRule != parse.grammar.invalidRule ? lower.defaultSkipRule : lower.target.triviaRule;
		if (lower.activeSkipRule == parse.grammar.invalidRule) {
			failLower(lower, result, offset, "template rule uses `@skip` without an active `@skipped` or `@default_skip` rule");
			return parse.grammar.invalidExpr;
		}
	} else {
		lower.activeSkipRule = lower.defaultSkipRule;
	}
	return lowerChoice(lower, tmpl.choiceEntity, result, depth + 1);
}

private parse.grammar.ExprId lowerKeywordTerm(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result) @trusted {
	const raw = directToken(lower, entity, lower.ids.keywordLit);
	fp.string.String decoded;
	scope(exit) fp.string.free(decoded);
	if (!decodeStringLiteral(lower, raw.text, raw.startByte, decoded, result))
		return parse.grammar.invalidExpr;
	const word = fp.string.slice(decoded);
	if (!parse.grammar.addReservedKeyword(*lower.target, word)) {
		failLower(lower, result, raw.startByte, "allocation refused while registering reserved keyword");
		return parse.grammar.invalidExpr;
	}
	immutable litExpr = parse.grammar.exprLiteral(*lower.target, word);
	immutable boundary = buildWordBoundaryNot(lower, raw.startByte, result);
	if (litExpr == parse.grammar.invalidExpr || boundary == parse.grammar.invalidExpr)
		return parse.grammar.invalidExpr;
	immutable keywordExpr = parse.grammar.exprToken(*lower.target, litExpr, parse.grammar.keywordToken);
	if (keywordExpr == parse.grammar.invalidExpr) {
		failLower(lower, result, raw.startByte, "allocation refused");
		return parse.grammar.invalidExpr;
	}
	immutable created = seqOf(*lower.target, [keywordExpr, boundary]);
	if (created == parse.grammar.invalidExpr) failLower(lower, result, raw.startByte, "allocation refused");
	return created;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerPrimary(ref LowerContext lower, ecrs.registry.EntityId entity, ref PegLoadResult result, size_t depth) @trusted {
	foreach (child; parse.cst.childrenOf(*lower.store, entity)) {
		immutable ruleId = parse.cst.syntaxNodeOf(*lower.store, child).ruleId;
		if (ruleId == lower.ids.group)
			return lowerChoice(lower, findChildByRule(*lower.store, child, lower.ids.choice), result, depth + 1);
		if (ruleId == lower.ids.anyDot) {
			immutable anyId = parse.grammar.exprAnyChar(*lower.target);
			if (anyId == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return anyId;
		}
		if (ruleId == lower.ids.backrefTerm) {
			const rawText = parse.cst.textOf(*lower.store, lower.root, child);
			const slotName = directToken(lower, child, lower.ids.ident).text;
			immutable slotId = parse.grammar.internCaptureSlot(*lower.target, slotName);
			if (slotId == parse.grammar.invalidCaptureSlot) {
				failLower(lower, result, parse.cst.spanOf(*lower.store, child).startByte, "capture slot limit exceeded");
				return parse.grammar.invalidExpr;
			}
			immutable mode = fp.string.startsWith(rawText, "i$") ? parse.grammar.BackrefMode.caseInsensitive : parse.grammar.BackrefMode.exact;
			immutable created = parse.grammar.exprBackref(*lower.target, slotId, mode);
			if (created == parse.grammar.invalidExpr) failLower(lower, result, 0, "allocation refused");
			return created;
		}
		if (ruleId == lower.ids.builtinExpr) return lowerBuiltinExpr(lower, child, result, depth + 1);
		if (ruleId == lower.ids.keywordTerm) return lowerKeywordTerm(lower, child, result);
		if (ruleId == lower.ids.stringTerm) {
			const raw = directToken(lower, child, lower.ids.stringLit);
			immutable caseInsensitive = lower.ids.caseFlag != parse.grammar.invalidRule && directToken(lower, child, lower.ids.caseFlag).text.length > 0;
			return lowerStringLiteral(lower, raw.text, raw.startByte, result, caseInsensitive);
		}
		if (ruleId == lower.ids.classTerm) {
			const raw = directToken(lower, child, lower.ids.charClass);
			return lowerCharClass(lower, raw.text, raw.startByte, result);
		}
		if (ruleId == lower.ids.unicodeTerm) {
			const raw = directToken(lower, child, lower.ids.unicodeClass);
			return lowerUnicodeClass(lower, raw.text, raw.startByte, result);
		}
		if (ruleId == lower.ids.templateCall) return lowerTemplateCall(lower, child, result, depth + 1);
		if (ruleId == lower.ids.ruleRef) {
			const ruleName = directToken(lower, child, lower.ids.ident).text;
			foreach (binding; lower.paramBindings)
				if (binding.name == ruleName) return binding.exprId;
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

private parse.grammar.ExprId lowerCaseInsensitiveLiteral(ref LowerContext lower, const(char)[] text, size_t baseOffset, ref PegLoadResult result) @trusted {
	if (text.length == 0) return parse.grammar.exprEmpty(*lower.target);
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) parts;
	scope(exit) fp.dynarray.free(parts);
	size_t chunkStart = 0;
	foreach (i, character; text) {
		if (!fp.string.ascii.isLetter(character)) continue;
		if (i > chunkStart) {
			immutable lit = parse.grammar.exprLiteral(*lower.target, text[chunkStart .. i]);
			if (lit == parse.grammar.invalidExpr || !fp.dynarray.pushBack(parts, lit)) {
				failLower(lower, result, baseOffset, "allocation refused");
				return parse.grammar.invalidExpr;
			}
		}
		immutable upper = cast(uint) fp.string.ascii.toUpper(character);
		immutable lowerCh = cast(uint) fp.string.ascii.toLower(character);
		immutable uint[2][2] pair = [[upper, upper], [lowerCh, lowerCh]];
		immutable cls = parse.grammar.exprCharClass(*lower.target, pair[]);
		if (cls == parse.grammar.invalidExpr || !fp.dynarray.pushBack(parts, cls)) {
			failLower(lower, result, baseOffset, "allocation refused");
			return parse.grammar.invalidExpr;
		}
		chunkStart = i + 1;
	}
	if (chunkStart < text.length) {
		immutable lit = parse.grammar.exprLiteral(*lower.target, text[chunkStart .. $]);
		if (lit == parse.grammar.invalidExpr || !fp.dynarray.pushBack(parts, lit)) {
			failLower(lower, result, baseOffset, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	immutable created = parse.grammar.exprSequence(*lower.target, fp.dynarray.slice(parts));
	if (created == parse.grammar.invalidExpr) failLower(lower, result, baseOffset, "allocation refused");
	return created;
}

private parse.grammar.ExprId lowerStringLiteral(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref PegLoadResult result, bool caseInsensitive = false) @trusted {
	fp.string.String literal;
	scope(exit) fp.string.free(literal);
	if (!decodeStringLiteral(lower, raw, baseOffset, literal, result))
		return parse.grammar.invalidExpr;
	if (caseInsensitive) return lowerCaseInsensitiveLiteral(lower, fp.string.slice(literal), baseOffset, result);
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

private struct ParsedCharClassBody {
	fp.dynarray.DynamicArray!(uint[2]) ranges;
	ushort unicodePosMask = 0;
	ushort unicodeNegMask = 0;
	parse.grammar.NegationMode negation = parse.grammar.NegationMode.positive;
	bool ok = false;
}

private size_t findTopLevelClassSubtract(const(char)[] inner) {
	size_t i = 0;
	while (i + 1 < inner.length) {
		if (inner[i] == '\\') {
			i += 2;
			continue;
		}
		if (inner[i] == '-' && inner[i + 1] == '-') return i;
		++i;
	}
	return fp.pointer.notFound;
}

private ParsedCharClassBody parseCharClassBody(ref LowerContext lower, const(char)[] rawInner, size_t baseOffset, ref PegLoadResult result) @trusted {
	ParsedCharClassBody parsed;
	const(char)[] inner = rawInner;
	if (inner.length > 0 && inner[0] == '^') {
		parsed.negation = parse.grammar.NegationMode.negated;
		inner = inner[1 .. $];
	}
	size_t cursor = 0;
	while (cursor < inner.length) {
		if (cursor + 1 < inner.length && inner[cursor] == '\\' && (inner[cursor + 1] == 'p' || inner[cursor + 1] == 'P')) {
			immutable unicode = parseUnicodeEscape(inner, cursor);
			if (!unicode.ok) {
				failLower(lower, result, baseOffset + cursor, unicode.errorText);
				return parsed;
			}
			if (unicode.negated) parsed.unicodeNegMask |= unicode.property;
			else parsed.unicodePosMask |= unicode.property;
			continue;
		}
		immutable lowUnit = readClassUnit(inner, cursor);
		if (!lowUnit.ok) {
			failLower(lower, result, baseOffset + cursor, "invalid escape in PEG character class");
			return parsed;
		}
		immutable low = lowUnit.value;
		uint high = low;
		if (cursor + 1 < inner.length && inner[cursor] == '-') {
			++cursor;
			immutable highUnit = readClassUnit(inner, cursor);
			if (!highUnit.ok) {
				failLower(lower, result, baseOffset + cursor, "invalid range end in PEG character class");
				return parsed;
			}
			high = highUnit.value;
			if (high < low) {
				failLower(lower, result, baseOffset + cursor, "reversed range in PEG character class");
				return parsed;
			}
		}
		if (!fp.dynarray.pushBack(parsed.ranges, [low, high])) {
			failLower(lower, result, baseOffset, "allocation refused");
			return parsed;
		}
	}
	if (fp.dynarray.size(parsed.ranges) > parse.grammar.maxCharClassRanges) {
		failLower(lower, result, baseOffset, "character class exceeds range limit");
		return parsed;
	}
	parsed.ok = true;
	return parsed;
}

private bool subtractCodepointRanges(const(uint[2])[] leftRanges, const(uint[2])[] rightRanges, ref fp.dynarray.DynamicArray!(uint[2]) output) @trusted {
	fp.dynarray.DynamicArray!(uint[2]) current;
	scope(exit) fp.dynarray.free(current);
	foreach (range; leftRanges)
		if (!fp.dynarray.pushBack(current, range)) return false;
	fp.dynarray.DynamicArray!(uint[2]) next;
	scope(exit) fp.dynarray.free(next);
	foreach (sub; rightRanges) {
		cast(void) fp.dynarray.resize(next, 0);
		foreach (i; 0 .. fp.dynarray.size(current)) {
			immutable item = current[i];
			if (sub[1] < item[0] || sub[0] > item[1]) {
				if (!fp.dynarray.pushBack(next, item)) return false;
			} else {
				if (sub[0] > item[0] && !fp.dynarray.pushBack(next, [item[0], sub[0] - 1])) return false;
				if (sub[1] < item[1] && !fp.dynarray.pushBack(next, [sub[1] + 1, item[1]])) return false;
			}
		}
		cast(void) fp.dynarray.resize(current, 0);
		foreach (i; 0 .. fp.dynarray.size(next))
			if (!fp.dynarray.pushBack(current, next[i])) return false;
	}
	foreach (i; 0 .. fp.dynarray.size(current))
		if (!fp.dynarray.pushBack(output, current[i])) return false;
	return true;
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerSubtractedCharClass(ref LowerContext lower, const(char)[] inner, size_t subPos, size_t baseOffset, ref PegLoadResult result, size_t depth) @trusted {
	size_t lhsEnd = subPos;
	while (lhsEnd > 0 && (inner[lhsEnd - 1] == ' ' || inner[lhsEnd - 1] == '\t')) --lhsEnd;
	size_t rhsStart = subPos + 2;
	while (rhsStart < inner.length && (inner[rhsStart] == ' ' || inner[rhsStart] == '\t')) ++rhsStart;
	const rhsText = inner[rhsStart .. $];
	auto leftClass = parseCharClassBody(lower, inner[0 .. lhsEnd], baseOffset + 1, result);
	scope(exit) fp.dynarray.free(leftClass.ranges);
	if (!leftClass.ok) return parse.grammar.invalidExpr;

	immutable rhsBracketed = rhsText.length >= 2 && rhsText[0] == '[' && rhsText[$ - 1] == ']';
	const rhsInner = rhsBracketed ? rhsText[1 .. $ - 1] : rhsText;
	immutable rhsBase = baseOffset + 1 + rhsStart + (rhsBracketed ? 1 : 0);
	parse.grammar.ExprId rhsExpr = parse.grammar.invalidExpr;
	if (rhsBracketed && findTopLevelClassSubtract(rhsInner) != fp.pointer.notFound) {
		rhsExpr = lowerCharClass(lower, rhsText, baseOffset + 1 + rhsStart, result, depth + 1);
	} else {
		auto rightClass = parseCharClassBody(lower, rhsInner, rhsBase, result);
		scope(exit) fp.dynarray.free(rightClass.ranges);
		if (!rightClass.ok) return parse.grammar.invalidExpr;
		immutable purePositiveRanges = leftClass.negation == parse.grammar.NegationMode.positive && rightClass.negation == parse.grammar.NegationMode.positive
			&& leftClass.unicodePosMask == 0 && leftClass.unicodeNegMask == 0 && rightClass.unicodePosMask == 0 && rightClass.unicodeNegMask == 0;
		if (purePositiveRanges) {
			fp.dynarray.DynamicArray!(uint[2]) diff;
			scope(exit) fp.dynarray.free(diff);
			if (!subtractCodepointRanges(fp.dynarray.slice(leftClass.ranges), fp.dynarray.slice(rightClass.ranges), diff)) {
				failLower(lower, result, baseOffset, "allocation refused");
				return parse.grammar.invalidExpr;
			}
			return fp.dynarray.size(diff) == 0 ? parse.grammar.exprNever(*lower.target) : parse.grammar.exprCharClass(*lower.target, fp.dynarray.slice(diff));
		}
		rhsExpr = parse.grammar.exprCharClass(*lower.target, fp.dynarray.slice(rightClass.ranges), rightClass.negation, rightClass.unicodePosMask, rightClass.unicodeNegMask);
	}
	if (lower.failed || rhsExpr == parse.grammar.invalidExpr) return parse.grammar.invalidExpr;
	immutable lhsExpr = parse.grammar.exprCharClass(*lower.target, fp.dynarray.slice(leftClass.ranges), leftClass.negation, leftClass.unicodePosMask, leftClass.unicodeNegMask);
	return lhsExpr == parse.grammar.invalidExpr ? parse.grammar.invalidExpr : seqOf(*lower.target, [parse.grammar.exprNot(*lower.target, rhsExpr), lhsExpr]);
}

// bounded: depth is capped at `maxPegDepth`
private parse.grammar.ExprId lowerCharClass(ref LowerContext lower, const(char)[] raw, size_t baseOffset, ref PegLoadResult result, size_t depth = 0) @trusted {
	if (raw.length < 2 || depth >= maxPegDepth) {
		failLower(lower, result, baseOffset, "unterminated character class");
		return parse.grammar.invalidExpr;
	}
	const inner = raw[1 .. $ - 1];
	immutable subPos = findTopLevelClassSubtract(inner);
	if (subPos != fp.pointer.notFound)
		return lowerSubtractedCharClass(lower, inner, subPos, baseOffset, result, depth);

	auto body = parseCharClassBody(lower, inner, baseOffset + 1, result);
	scope(exit) fp.dynarray.free(body.ranges);
	if (!body.ok) return parse.grammar.invalidExpr;
	immutable created = parse.grammar.exprCharClass(*lower.target, fp.dynarray.slice(body.ranges), body.negation, body.unicodePosMask, body.unicodeNegMask);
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
	assert(stage1Loaded.rulesLoaded == 70, "peg.peg defines all 70 meta-grammar rules");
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
		"@skipped\nws <- [ \\t]*\n";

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
	auto noTriviaLoaded = parsePegInto(noTriviaGrammar, "prog <- expr !.\n@pratt(none)\nexpr <- '(' expr ')' / [0-9]+\n  | left add <- '+'\n@skipped\nws <- ' '*\n");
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
		"@skipped\n" ~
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
		"@skipped\nws <- [ \\t\\r\\n]*\n";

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

@system unittest {
	// Compile-time `.peg` extensions: templates, auto-skip, keywords, overlays, bounded repeats, case-insensitive literals, and subtracted classes.
	static immutable string basePeg =
		"@word(IdentCont)\n" ~
		"@default_skip(ws)\n" ~
		"sepBy(item, sep) <- item (sep item)*\n" ~
		"sepByTrail(item, sep) <- item (sep item)* sep?\n" ~
		"prog <- stmt+ !.\n" ~
		"stmt <- `select` sepBy(ident, ',') ';' / `let` ident '=' hex4 ';' / list_stmt\n" ~
		"list_stmt <- '[' sepBy(ident, ',') ']' ';' / '(' sepByTrail(ident, ',') ')' ';'\n" ~
		"@skip(none)\n" ~
		"hex4 <- [0-9a-fA-F]{2,4} / 'ok'i [a-z -- aeiou]{3}\n" ~
		"@keyword\n" ~
		"extra_kw <- 'yield'\n" ~
		"@token\n" ~
		"ident <- !<reserved> [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@token\n" ~
		"IdentCont <- [a-zA-Z0-9_]\n" ~
		"ext <- 'base'\n" ~
		"dead <- <never>\n" ~
		"@skipped\n" ~
		"ws <- [ \\t\\r\\n]*\n";

	static immutable string overlayPeg =
		"ext /= 'after'\n" ~
		"ext =/ 'before'\n" ~
		"stmt /= 'ext' ext ';' / 'kw' <reserved> ';'\n" ~
		"dead <- <super> / 'alive'\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto baseLoaded = parsePegInto(grammar, basePeg);
	scope(exit) free(baseLoaded);
	assert(baseLoaded.ok, "extended base PEG grammar loads cleanly");
	auto extLoaded = parsePegInto(grammar, overlayPeg);
	scope(exit) free(extLoaded);
	assert(extLoaded.ok, "overlay grammar with /=, =/, <super>, and <never> loads cleanly");

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "extended + overlay PEG grammar compiles cleanly");

	static immutable string sample =
		"select alpha, beta;\n" ~
		"let select_var = ab12;\n" ~
		"let x = OKbcd;\n" ~
		"[a, b, c];\n" ~
		"(x, y,);\n" ~
		"ext before;\n" ~
		"ext base;\n" ~
		"ext after;\n" ~
		"kw yield;\n";
	auto parsed = parse.vm.parseDocument(compiled, sample);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "all compile-time PEG extensions parse cleanly");

	// Reserved keyword rejected as identifier; vowel rejected by [a-z -- aeiou]{3}; `<never>` never matches.
	static immutable string[3] badSamples = [
		"let yield = ab;\n",
		"let x = okabc;\n",
		"let x = 1;\n",
	];
	foreach (bad; badSamples) {
		auto failed = parse.vm.parseDocument(compiled, bad);
		scope(exit) parse.vm.free(failed);
		assert(!failed.ok, "invalid extended PEG input is rejected");
	}
}

@system unittest {
	// Named CST child fields (`field:expr`), `@expect`, `^"msg"` / `^label("msg")`, `<until>` / `<sync>`, and Pratt `ternary` fixity.
	static immutable string pegSrc =
		"@skip\n" ~
		"prog <- stmt+ !.\n" ~
		"@skip(ws)\n" ~
		"stmt <- target:ident '=' value:expr ';' (tag:ident)* / bad_stmt\n" ~
		"@skip\n" ~
		"bad_stmt <- ('bad' ^my_err(\"invalid statement\"))~my_err(<sync(';')>)\n" ~
		"@pratt\n" ~
		"expr <- primary\n" ~
		"  -- additive:\n" ~
		"  | left add <- '+'\n" ~
		"  -- ternary:\n" ~
		"  @skip\n" ~
		"  | ternary cond <- '?' expr ':'\n" ~
		"primary <- ident / num\n" ~
		"@expect(\"an identifier\")\n" ~
		"@token\n" ~
		"ident <- [a-z]+\n" ~
		"@token\n" ~
		"num <- [0-9]+\n" ~
		"@skipped\n" ~
		"ws <- [ \\t\\r\\n]*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parsePegInto(grammar, pegSrc);
	scope(exit) free(loaded);
	assert(loaded.ok, "fields + diagnostics + ternary Pratt grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "fields + diagnostics + ternary Pratt grammar compiles");
	assert(compiled.hasFields, "compiled grammar marks hasFields");

	immutable targetField = parse.grammar.findCompiledField(compiled, "target");
	immutable valueField = parse.grammar.findCompiledField(compiled, "value");
	immutable tagField = parse.grammar.findCompiledField(compiled, "tag");
	assert(targetField != parse.grammar.invalidField, "target field id interns");
	assert(valueField != parse.grammar.invalidField, "value field id interns");
	assert(tagField != parse.grammar.invalidField, "tag field id interns");

	// Verify fields in both compact and expanded CST modes, plus right-associative ternary chaining.
	static immutable string sample = "x = a ? b : c ? d : e + 1; foo bar\n";
	foreach (mode; [parse.cst.CstStorageMode.compact, parse.cst.CstStorageMode.expanded]) {
		parse.vm.ParseOptions options;
		options.storageMode = mode;
		auto parsed = parse.vm.parseDocument(compiled, sample, options);
		scope(exit) parse.vm.free(parsed);
		assert(parsed.ok, "fields + ternary input parses cleanly");
		immutable stmtNode = parse.cst.childrenOf(parsed.tree.store, parsed.tree.root)[0];
		immutable targetChild = parse.cst.findChildByField(parsed.tree.store, stmtNode, targetField);
		immutable valueChild = parse.cst.findChildByField(parsed.tree.store, stmtNode, valueField);
		assert(targetChild != ecrs.registry.invalidEntity, "target field child found");
		assert(valueChild != ecrs.registry.invalidEntity, "value field child found");
		assert(parse.cst.textOf(parsed.tree.store, parsed.tree.root, targetChild) == "x", "target field captures `x`");
		assert(parse.cst.fieldOf(parsed.tree.store, targetChild) == targetField, "fieldOf returns targetField");
		assert(parse.cst.countChildrenByField(parsed.tree.store, stmtNode, tagField) == 2, "repeated tag field finds both tags");
		immutable secondTag = parse.cst.findChildByField(parsed.tree.store, stmtNode, tagField, 1);
		assert(parse.cst.textOf(parsed.tree.store, parsed.tree.root, secondTag) == "bar", "second tag occurrence is `bar`");
		immutable exprRule = parse.grammar.findRule(grammar, "expr");
		immutable condRule = parse.grammar.findRule(grammar, "cond");
		assert(parse.cst.syntaxNodeOf(parsed.tree.store, valueChild).ruleId == exprRule, "value field captures expr wrapper node");
		immutable condNode = parse.cst.childrenOf(parsed.tree.store, valueChild)[0];
		assert(parse.cst.syntaxNodeOf(parsed.tree.store, condNode).ruleId == condRule, "top-level expression inside expr is ternary cond");
		const condChildren = parse.cst.childrenOf(parsed.tree.store, condNode);
		size_t operandCount = 0;
		ecrs.registry.EntityId thirdOperand = ecrs.registry.invalidEntity;
		foreach (child; condChildren) {
			immutable childNode = parse.cst.syntaxNodeOf(parsed.tree.store, child);
			if (childNode.kind == parse.cst.NodeKind.trivia || childNode.ruleId == parse.grammar.invalidRule) continue;
			if (compiled.rules[childNode.ruleId].role == parse.grammar.RuleRole.trivia) continue;
			if (operandCount == 2) thirdOperand = child;
			operandCount++;
		}
		assert(operandCount == 3, "ternary Pratt node has 3 syntax operands");
		assert(thirdOperand != ecrs.registry.invalidEntity, "ternary third operand exists");
		assert(parse.cst.syntaxNodeOf(parsed.tree.store, thirdOperand).ruleId == condRule, "ternary Pratt is right-associative");
	}

	// Custom failure message + `<sync(';')>` recovery and `@expect("an identifier")` diagnostic.
	auto customErr = parse.vm.parseDocument(compiled, "bad broken stuff; y = 1;\n");
	scope(exit) parse.vm.free(customErr);
	assert(!customErr.ok, "custom ^label(\"msg\") reports parse failure");
	assert(customErr.errorCount == 1, "custom ^label(\"msg\") reports one recovered error");
	const diags = parse.cst.diagnosticsOf(customErr.tree.store, customErr.tree.root);
	assert(diags.length == 1, "one diagnostic entity attached");
	const diagComp = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(customErr.tree.store, diags[0]);
	assert(fp.string.contains(diagComp.message, "invalid statement", 0), "custom error message propagates verbatim");

	auto expectErr = parse.vm.parseDocument(compiled, "x = 1; 999");
	scope(exit) parse.vm.free(expectErr);
	assert(!expectErr.ok, "unexpected number reports error");
}

@system unittest {
	// Malformed extended PEG constructs report clean errors, and allocation refusal cleans up without leaking.
	static immutable string[9] badExtended = [
		"sepBy(a, b) <- a b\nstart <- sepBy('x')\n",
		"loop(x) <- loop(x)\nstart <- loop('a')\n",
		"start <- <super>\n",
		"start <- 'a'{5,2}\n",
		"@indent_policy(tabs: bogus)\nstart <- 'a'\n",
		"start <- <unknown_builtin>\n",
		"start <- <until()>\n",
		"start ::= 'a'\n",
		"start <- 'a' % ','\n",
	];
	foreach (bad; badExtended) {
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parsePegInto(grammar, bad);
		scope(exit) free(loaded);
		assert(!loaded.ok, "invalid extended PEG syntax is rejected");
		assert(fp.string.size(loaded.errorMessage) > 0, "rejected extended PEG sets errorMessage");
	}

	static immutable string oomPeg =
		"@word(wc)\n@default_skip(ws)\n" ~
		"pair(a, b) <- left:a ':' right:b\n" ~
		"prog <- `kw` pair(ident, [a-z -- aeiou]{2}) !.\n" ~
		"@token\nident <- !<reserved> [a-z]+\n" ~
		"@token\nwc <- [a-z]\n" ~
		"@skipped\nws <- [ \\t]*\n";
	auto meta = buildPegMetaGrammar();
	scope(exit) parse.grammar.free(meta);
	auto compiledMeta = parse.grammar.compileGrammar(meta);
	scope(exit) parse.grammar.free(compiledMeta);
	auto parsedPeg = parse.vm.parseDocument(compiledMeta, oomPeg);
	scope(exit) parse.vm.free(parsedPeg);
	assert(parsedPeg.ok, "OOM extended PEG parses cleanly");

	for (size_t budget = 0; budget < 64; ++budget) {
		parse.grammar.Grammar trial;
		immutable previous = fp.testing.limitAllocations(budget);
		auto lowered = lowerPegCst(trial, compiledMeta, parsedPeg.tree.store, parsedPeg.tree.root);
		fp.testing.restoreAllocator(previous);
		immutable ok = lowered.ok;
		free(lowered);
		parse.grammar.free(trial);
		if (ok) break;
	}
}
