/// Example-based `bad` -> `good` diagnostics and quick-fixes: Tier 1 failure fingerprints, Tier 2 failure-only synthesized error productions with metavariable subtree capture, and build-time self-verification.
module parse.fixit;

static import ecrs.context;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.string.ascii;
static import parse.cst;
static import parse.grammar;
static import parse.vm;
static import std.algorithm.sorting;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum number of segments parsed from a single `bad` or `good` template.
enum size_t maxTemplateSegments = 64;

/// Compilation strategy for a `FixitExample`.
public alias FixitTier = parse.grammar.FixitTier;

/// Reason a fix-it example failed build-time self-verification.
enum VerifyFailureKind : ubyte {
	unknownMetaRule, /// A `$var:RuleName` metavariable names a rule absent from the grammar.
	unboundGoodVariable, /// A `$var` in `goodTemplate` is not bound in `badTemplate`.
	missingSampleBinding, /// A metavariable has no sample binding for self-verification.
	badExampleAccepted, /// The `bad` sample unexpectedly parsed cleanly under the base grammar.
	fixitDidNotTrigger, /// Parsing the `bad` sample with the compiled fix-it table emitted no quick-fix.
	fixitOutputMismatch, /// Applying the synthesized `TextEdit` to `bad` did not produce `good`.
	goodExampleRejected, /// The `good` sample failed to parse cleanly with zero errors.
	fingerprintCollision, /// Two examples collided on the same failure fingerprint or matched each other's `bad` sample.
}

/// Concrete sample value bound to a template metavariable for build-time self-verification.
public alias MetaSample = parse.grammar.MetaSample;

/// Declarative `bad` -> `good` diagnostic and quick-fix example.
public alias FixitExample = parse.grammar.FixitExample;

/// Collection of declarative `FixitExample` entries before compilation.
public alias FixitSet = parse.grammar.FixitSet;

/// One failure discovered by `verifyFixits`.
struct VerifyFailure {
	size_t exampleIndex = 0; /// Index into `FixitSet.examples`.
	size_t otherIndex = fp.pointer.notFound; /// Colliding example index on `fingerprintCollision`, or `notFound`.
	fp.string.String detail; /// Owned explanation of the verification failure.
	VerifyFailureKind kind = VerifyFailureKind.badExampleAccepted; /// Failure category.
}

/// Result of build-time self-verification across all examples in a `FixitTable`.
/// Release with `scope(exit) free(report)`.
struct VerifyReport {
	fp.dynarray.DynamicArray!VerifyFailure failures; /// All verification failures found.
	size_t examplesVerified = 0; /// Total examples checked.
	bool ok = false; /// True if every example passed every verification invariant.
}

/// Compiled Tier-1 failure fingerprint entry.
struct FingerprintEntry {
	size_t exampleIndex = 0; /// Source example index.
	ptrdiff_t relativeStart = 0; /// Byte delta from `failureOffset` to edit start.
	size_t deleteLength = 0; /// Number of bytes replaced starting at `failureOffset + relativeStart`.
	fp.string.String expectedText; /// Expected token slice at the failure site.
	fp.string.String unexpectedText; /// Unexpected token slice at the failure site.
	fp.string.String replacement; /// Minimal replacement string synthesized from `bad` -> `good`.
	fp.string.String code; /// Diagnostic code.
	fp.string.String message; /// Diagnostic message.
	fp.string.String fixTitle; /// Quick-fix title.
	parse.grammar.RuleId[parse.vm.maxRuleStackSuffix] ruleStack; /// Innermost-last rule stack suffix.
	ubyte ruleStackLength = 0; /// Number of valid rule ids in `ruleStack`.
}

/// One piece of a compiled `goodTemplate` (either literal text or a captured metavariable slot).
struct GoodPart {
	fp.string.String literal; /// Verbatim text when `metaSlot == uint.max`.
	uint metaSlot = uint.max; /// Metavariable capture index, or `uint.max` for a literal piece.
}

/// Compiled Tier-2 failure-only error production.
struct ErrorProduction {
	size_t exampleIndex = 0; /// Source example index.
	uint entryPc = parse.grammar.noTarget; /// Unreachable failure-only bytecode entry point in `CompiledGrammar.code`.
	uint metaCount = 0; /// Number of metavariable capture slots.
	fp.string.String code; /// Diagnostic code.
	fp.string.String message; /// Diagnostic message.
	fp.string.String fixTitle; /// Quick-fix title.
	fp.dynarray.DynamicArray!GoodPart goodParts; /// Parsed replacement template pieces.
}

/// Compiled fix-it index combining Tier-1 failure fingerprints and Tier-2 failure-only error productions.
/// Release with `scope(exit) free(table)`.
struct FixitTable {
	fp.dynarray.DynamicArray!FingerprintEntry fingerprints; /// Tier-1 indexed failure fingerprints.
	fp.dynarray.DynamicArray!ErrorProduction productions; /// Tier-2 failure-only error productions.
	fp.dynarray.DynamicArray!VerifyFailure compileFailures; /// Template or fingerprint errors detected during compilation.
	parse.grammar.RuleId triviaRule = parse.grammar.invalidRule; /// Trivia rule skipped inside Tier-2 productions.
	bool ok = false; /// True if all examples compiled without template errors or allocation refusals.
}


// --- lifecycle ---------------------------------------------------------------

/// Releases all examples owned by `set`, leaving it empty.
///
/// Params:
///   set = Fix-it set to release.
///
/// Examples:
/// ---
/// FixitSet set;
/// assert(addExample(set, "E1", "bad syntax", "Fix", "a", "b") == 0);
/// free(set);
/// assert(fp.dynarray.size(set.examples) == 0);
/// ---
void free(ref FixitSet set) {
	fp.dynarray.free(set.examples);
	set = FixitSet.init;

	assert(fp.dynarray.size(set.examples) == 0, "fixit set emptied after free");
}

/// Releases all compiled fingerprints, productions, and diagnostics in `table`, leaving it empty.
///
/// Params:
///   table = Compiled fix-it table to release.
///
/// Examples:
/// ---
/// FixitTable table;
/// free(table);
/// assert(!table.ok);
/// ---
void free(ref FixitTable table) {
	fp.dynarray.free(table.fingerprints);
	fp.dynarray.free(table.productions);
	fp.dynarray.free(table.compileFailures);
	table = FixitTable.init;

	assert(!table.ok, "fixit table cleared after free");
}

/// Releases all verification failures owned by `report`, leaving it empty.
///
/// Params:
///   report = Verification report to release.
///
/// Examples:
/// ---
/// VerifyReport report;
/// free(report);
/// assert(!report.ok);
/// ---
void free(ref VerifyReport report) {
	fp.dynarray.free(report.failures);
	report = VerifyReport.init;

	assert(!report.ok, "verify report cleared after free");
}


// --- building examples and applying edits ------------------------------------

/// Appends a declarative `bad` -> `good` example to `set`, returning its index or `fp.pointer.notFound` on refusal.
public alias addExample = parse.grammar.addFixitExample;

/// Attaches a concrete sample value for metavariable `name` on example `exampleIndex` for build-time self-verification.
public alias addSampleBinding = parse.grammar.addFixitSample;

/// Applies non-overlapping `edits` to `source` in descending byte order and returns the rewritten UTF-8 string, or null on refusal.
///
/// Params:
///   source = Original UTF-8 source text.
///   edits = Slice of byte-range edits to apply.
///
/// Returns: Rewritten `fp.string.String`, or null on allocation refusal or invalid edit bounds.
///
/// Examples:
/// ---
/// static import fp.string;
/// static import parse.cst;
/// parse.cst.TextEdit[1] edits;
/// edits[0] = parse.cst.TextEdit(4, 4, fp.string.clone(")").get);
/// scope(exit) fp.string.free(edits[0].replacement);
/// auto applied = applyTextEdits("foo(", edits[]);
/// assert(!applied.isNull);
/// scope(exit) fp.string.free(applied.get);
/// assert(fp.string.equal(applied.get, "foo()"));
/// ---
std.typecons.Nullable!(fp.string.String) applyTextEdits(const(char)[] source, const(parse.cst.TextEdit)[] edits) @trusted {
	fp.dynarray.DynamicArray!size_t order;
	scope(exit) fp.dynarray.free(order);
	foreach (i; 0 .. edits.length) {
		if (edits[i].startByte > edits[i].endByte || edits[i].endByte > source.length)
			return typeof(return).init;
		if (!fp.dynarray.pushBack(order, i)) return typeof(return).init;
	}
	if (fp.dynarray.size(order) > 1) {
		sortIndicesByStart(fp.dynarray.slice(order), edits);
	}

	fp.string.String output;
	size_t cursor = 0;
	foreach (index; fp.dynarray.slice(order)) {
		const edit = &edits[index];
		if (edit.startByte < cursor) {
			fp.string.free(output);
			return typeof(return).init;
		}
		if (!fp.string.append(output, source[cursor .. edit.startByte], fp.string.slice(edit.replacement))) {
			fp.string.free(output);
			return typeof(return).init;
		}
		cursor = edit.endByte;
	}
	if (!fp.string.append(output, source[cursor .. $])) {
		fp.string.free(output);
		return typeof(return).init;
	}
	return typeof(return)(output);
}


// --- compilation, advisor wiring, and self-verification ----------------------

/// Compiles every example in `set` into `FixitTable`, indexing Tier-1 failure fingerprints and appending Tier-2 failure-only error productions to `grammar`'s unreachable tail.
///
/// Params:
///   grammar = Compiled grammar whose unreachable failure-only tail receives Tier-2 productions.
///   set = Declarative `bad` -> `good` examples to compile.
///
/// Returns: Compiled `FixitTable`; release with `free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'let' ' ' ident ' ' '=' ' ' num !.\nident <- [a-z]+\nnum <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// FixitSet set;
/// scope(exit) free(set);
/// immutable exampleIndex = addExample(set, "E1", "use `=` instead of `:=`", "Replace `:=` with `=`", "let $name:ident := $value:num", "let $name = $value");
/// assert(addSampleBinding(set, exampleIndex, "name", "x"));
/// assert(addSampleBinding(set, exampleIndex, "value", "1"));
/// auto table = compileFixits(compiled, set);
/// scope(exit) free(table);
/// assert(table.ok);
/// ---
FixitTable compileFixits(ref parse.grammar.CompiledGrammar grammar, ref const FixitSet set) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before compileFixits");

	FixitTable table;
	table.triviaRule = detectTriviaRule(grammar);
	bool clean = true;
	foreach (i; 0 .. fp.dynarray.size(set.examples)) {
		const example = &set.examples[i];
		immutable useTier2 = chooseTier(*example) == FixitTier.errorProduction;
		if (useTier2) {
			if (!compileErrorProduction(grammar, table, i, *example)) clean = false;
		} else {
			if (!compileFingerprint(grammar, table, i, *example)) clean = false;
		}
	}
	table.ok = clean && fp.dynarray.size(table.compileFailures) == 0;
	return table;
}

/// Builds a `parse.vm.RecoveryAdvisor` backed by `table` (zero cost on valid code; invoked only on parse failures).
/// `table` must outlive any parse using the returned advisor.
///
/// Params:
///   table = Compiled fix-it table.
///
/// Returns: `parse.vm.RecoveryAdvisor` wired to `table`'s Tier-1 fingerprints and Tier-2 productions.
///
/// Examples:
/// ---
/// FixitTable table;
/// const advisor = advisorFor(table);
/// assert(advisor.tryErrorProduction !is null);
/// assert(advisor.matchFingerprint !is null);
/// ---
parse.vm.RecoveryAdvisor advisorFor(ref const FixitTable table) @trusted {
	parse.vm.RecoveryAdvisor advisor;
	advisor.tryErrorProduction = &tryTableErrorProduction;
	advisor.matchFingerprint = &matchTableFingerprint;
	advisor.userData = cast(void*) &table;
	return advisor;
}

/// Convenience wrapper parsing `source` with `table` wired as the failure-only recovery advisor.
///
/// Params:
///   grammar = Compiled grammar (including any Tier-2 bytecode appended by `compileFixits`).
///   table = Compiled fix-it table.
///   source = UTF-8 source text to parse.
///
/// Returns: Self-contained `parse.vm.ParseResult`; release with `parse.vm.free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- [a-z]+ !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// FixitSet set;
/// scope(exit) free(set);
/// auto table = compileFixits(compiled, set);
/// scope(exit) free(table);
/// auto parsed = parseWithFixits(compiled, table, "abc");
/// scope(exit) parse.vm.free(parsed);
/// assert(parsed.ok);
/// ---
parse.vm.ParseResult parseWithFixits(ref const parse.grammar.CompiledGrammar grammar, ref const FixitTable table, const(char)[] source) {
	parse.vm.ParseOptions options;
	options.advisor = advisorFor(table);
	return parse.vm.parseDocument(grammar, source, options);
}

/// Runs build-time self-verification on every example in `set` against `grammar` and `table`:
/// verifies every `bad` fails the base grammar, triggers its fix-it, applies cleanly to produce `good`, `good` parses cleanly with zero errors, and no two examples collide on the same failure fingerprint or `bad` sample.
///
/// Params:
///   grammar = Compiled grammar with Tier-2 productions appended.
///   set = Original declarative examples providing templates and sample bindings.
///   table = Compiled fix-it table to verify.
///
/// Returns: `VerifyReport` detailing any verification failures; release with `free`.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'let' ' ' ident ' ' '=' ' ' num !.\nident <- [a-z]+\nnum <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// FixitSet set;
/// scope(exit) free(set);
/// immutable exampleIndex = addExample(set, "E1", "use `=` instead of `:=`", "Replace `:=` with `=`", "let $name:ident := $value:num", "let $name = $value");
/// assert(addSampleBinding(set, exampleIndex, "name", "x"));
/// assert(addSampleBinding(set, exampleIndex, "value", "1"));
/// auto table = compileFixits(compiled, set);
/// scope(exit) free(table);
/// auto report = verifyFixits(compiled, set, table);
/// scope(exit) free(report);
/// assert(report.ok);
/// ---
VerifyReport verifyFixits(ref const parse.grammar.CompiledGrammar grammar, ref const FixitSet set, ref const FixitTable table) @trusted {
	assert(grammar.ok, "compiled grammar must be valid before verifyFixits");

	VerifyReport report;
	foreach (i; 0 .. fp.dynarray.size(table.compileFailures)) {
		const failure = &table.compileFailures[i];
		cast(void) pushVerifyFailure(report, failure.exampleIndex, failure.otherIndex, failure.kind, fp.string.slice(failure.detail));
	}
	checkFingerprintCollisions(table, report);
	foreach (i; 0 .. fp.dynarray.size(set.examples)) {
		++report.examplesVerified;
		verifySingleExample(grammar, set, table, i, report);
	}
	report.ok = fp.dynarray.size(report.failures) == 0;
	return report;
}


// --- helpers -----------------------------------------------------------------

private struct TemplateToken {
	const(char)[] text;
	const(char)[] ruleName;
	bool isMeta;
	bool precededBySpace;
}

private bool cloneIntoField(ref fp.string.String target, const(char)[] text) {
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(text);
	if (copied.isNull) return false;
	target = copied.get;
	return true;
}

private void sortIndicesByStart(size_t[] order, const(parse.cst.TextEdit)[] edits) {
	foreach (i; 1 .. order.length) {
		immutable key = order[i];
		size_t slot = i;
		while (slot > 0 && edits[order[slot - 1]].startByte > edits[key].startByte) {
			order[slot] = order[slot - 1];
			--slot;
		}
		order[slot] = key;
	}
}

private parse.grammar.RuleId detectTriviaRule(ref const parse.grammar.CompiledGrammar grammar) @trusted {
	if (grammar.triviaRule != parse.grammar.invalidRule) return grammar.triviaRule;
	immutable underscore = parse.grammar.findCompiledRule(grammar, "_");
	if (underscore != parse.grammar.invalidRule) return underscore;
	return parse.grammar.findCompiledRule(grammar, "wsc");
}

private bool templateHasMeta(const(char)[] text) {
	foreach (i; 0 .. text.length) {
		if (text[i] == '$' && i + 1 < text.length && fp.string.ascii.isLetter(text[i + 1]))
			return true;
	}
	return false;
}

private FixitTier chooseTier(ref const FixitExample example) {
	if (example.tier != FixitTier.automatic) return example.tier;
	return templateHasMeta(fp.string.slice(example.badTemplate)) ? FixitTier.errorProduction : FixitTier.fingerprint;
}

private bool isMetaIdentChar(char character) {
	return fp.string.ascii.isLetter(character) || fp.string.ascii.isDigit(character) || character == '_';
}

private bool isTemplateSpace(char character) {
	return character == ' ' || character == '\t' || character == '\n' || character == '\r';
}

private bool tokenizeBadTemplate(const(char)[] text, ref fp.dynarray.DynamicArray!TemplateToken tokens) @trusted {
	size_t cursor = 0;
	while (cursor < text.length) {
		immutable spaceStart = cursor;
		while (cursor < text.length && isTemplateSpace(text[cursor])) ++cursor;
		if (cursor >= text.length) break;
		immutable hadSpace = cursor > spaceStart;
		if (fp.dynarray.size(tokens) >= maxTemplateSegments) return false;

		if (text[cursor] == '$' && cursor + 1 < text.length && fp.string.ascii.isLetter(text[cursor + 1])) {
			immutable nameStart = cursor + 1;
			cursor = nameStart;
			while (cursor < text.length && isMetaIdentChar(text[cursor])) ++cursor;
			const varName = text[nameStart .. cursor];
			const(char)[] ruleName = null;
			if (cursor < text.length && text[cursor] == ':') {
				++cursor;
				immutable ruleStart = cursor;
				while (cursor < text.length && isMetaIdentChar(text[cursor])) ++cursor;
				ruleName = text[ruleStart .. cursor];
			}
			if (!fp.dynarray.pushBack(tokens, TemplateToken(varName, ruleName, true, hadSpace))) return false;
			continue;
		}
		immutable litStart = cursor;
		if (isMetaIdentChar(text[cursor])) {
			while (cursor < text.length && isMetaIdentChar(text[cursor])) ++cursor;
		} else if (cursor + 1 < text.length && ((text[cursor] == ':' && text[cursor + 1] == '=') || (text[cursor] == '-' && text[cursor + 1] == '>') || (text[cursor] == '|' && text[cursor + 1] == '>') || (text[cursor] == '=' && text[cursor + 1] == '>'))) {
			cursor += 2;
		} else {
			++cursor;
		}
		if (!fp.dynarray.pushBack(tokens, TemplateToken(text[litStart .. cursor], null, false, hadSpace))) return false;
	}
	return true;
}

private bool pushCompileFailure(ref FixitTable table, size_t exampleIndex, size_t otherIndex, VerifyFailureKind kind, const(char)[] detail) @trusted {
	VerifyFailure failure;
	failure.exampleIndex = exampleIndex;
	failure.otherIndex = otherIndex;
	failure.kind = kind;
	if (!cloneIntoField(failure.detail, detail)) return false;
	return fp.dynarray.pushBack(table.compileFailures, failure);
}

private bool pushVerifyFailure(ref VerifyReport report, size_t exampleIndex, size_t otherIndex, VerifyFailureKind kind, const(char)[] detail) @trusted {
	VerifyFailure failure;
	failure.exampleIndex = exampleIndex;
	failure.otherIndex = otherIndex;
	failure.kind = kind;
	if (!cloneIntoField(failure.detail, detail)) return false;
	return fp.dynarray.pushBack(report.failures, failure);
}

private uint internCompiledLiteral(ref parse.grammar.CompiledGrammar grammar, const(char)[] text) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.literals))
		if (fp.string.equal(grammar.literals[i], text)) return cast(uint) i;
	fp.string.String copied;
	if (!cloneIntoField(copied, text)) return uint.max;
	if (!fp.dynarray.pushBack(grammar.literals, copied)) return uint.max;
	return cast(uint)(fp.dynarray.size(grammar.literals) - 1);
}

private bool emitCompiled(ref parse.grammar.CompiledGrammar grammar, parse.grammar.OpCode opcode, uint operand = 0) @trusted {
	if (fp.dynarray.size(grammar.code) >= parse.grammar.maxExprCount * 4) return false;
	return fp.dynarray.pushBack(grammar.code, parse.grammar.Instruction(operand, 0, opcode, 0));
}

private bool emitWhitespaceSkip(ref parse.grammar.CompiledGrammar grammar, parse.grammar.RuleId triviaRule, bool required) @trusted {
	if (triviaRule != parse.grammar.invalidRule && !required)
		return emitCompiled(grammar, parse.grammar.OpCode.call, triviaRule);
	static immutable uint[2][2] spaces = [['\t', '\r'], [' ', ' ']];
	immutable rangeStart = cast(uint) fp.dynarray.size(grammar.charRanges);
	foreach (range; spaces)
		if (!fp.dynarray.pushBack(grammar.charRanges, range)) return false;
	immutable classIndex = cast(uint) fp.dynarray.size(grammar.charClasses);
	if (!fp.dynarray.pushBack(grammar.charClasses, parse.grammar.makeCharClassSpan(spaces[], rangeStart, parse.grammar.NegationMode.positive)))
		return false;
	if (required && !emitCompiled(grammar, parse.grammar.OpCode.matchCharClass, classIndex)) return false;
	if (triviaRule != parse.grammar.invalidRule)
		return emitCompiled(grammar, parse.grammar.OpCode.call, triviaRule);
	immutable choicePc = cast(uint) fp.dynarray.size(grammar.code);
	if (!emitCompiled(grammar, parse.grammar.OpCode.choice, 0)) return false;
	immutable loopPc = cast(uint) fp.dynarray.size(grammar.code);
	if (!emitCompiled(grammar, parse.grammar.OpCode.matchCharClass, classIndex)) return false;
	if (!emitCompiled(grammar, parse.grammar.OpCode.partialCommit, loopPc)) return false;
	grammar.code[choicePc].operand = cast(uint) fp.dynarray.size(grammar.code);
	return true;
}

private bool compileErrorProduction(ref parse.grammar.CompiledGrammar grammar, ref FixitTable table, size_t exampleIndex, ref const FixitExample example) @trusted {
	fp.dynarray.DynamicArray!TemplateToken tokens;
	scope(exit) fp.dynarray.free(tokens);
	if (!tokenizeBadTemplate(fp.string.slice(example.badTemplate), tokens) || fp.dynarray.size(tokens) == 0)
		return false;

	fp.dynarray.DynamicArray!(const(char)[]) metaNames;
	scope(exit) fp.dynarray.free(metaNames);

	ErrorProduction production;
	production.exampleIndex = exampleIndex;
	production.entryPc = cast(uint) fp.dynarray.size(grammar.code);
	if (!cloneIntoField(production.code, fp.string.slice(example.code)) || !cloneIntoField(production.message, fp.string.slice(example.message)) || !cloneIntoField(production.fixTitle, fp.string.slice(example.fixTitle))) {
		fp.lifecycle.endLifetime(production);
		return false;
	}

	bool previousWasWord = false;
	foreach (i; 0 .. fp.dynarray.size(tokens)) {
		const token = tokens[i];
		if (i > 0) {
			immutable needSpace = token.precededBySpace && previousWasWord && (token.isMeta || isMetaIdentChar(token.text[0]));
			if (!emitWhitespaceSkip(grammar, table.triviaRule, needSpace)) {
				fp.lifecycle.endLifetime(production);
				return false;
			}
		}
		if (token.isMeta) {
			immutable ruleId = parse.grammar.findCompiledRule(grammar, token.ruleName);
			if (ruleId == parse.grammar.invalidRule) {
				cast(void) pushCompileFailure(table, exampleIndex, fp.pointer.notFound, VerifyFailureKind.unknownMetaRule, "metavariable references unknown grammar rule");
				fp.lifecycle.endLifetime(production);
				return false;
			}
			immutable slot = cast(uint) fp.dynarray.size(metaNames);
			if (slot >= parse.vm.maxMetaCaptures || !fp.dynarray.pushBack(metaNames, token.text)) {
				fp.lifecycle.endLifetime(production);
				return false;
			}
			if (!emitCompiled(grammar, parse.grammar.OpCode.captureMetaStart, slot) || !emitCompiled(grammar, parse.grammar.OpCode.call, ruleId) || !emitCompiled(grammar, parse.grammar.OpCode.captureMetaEnd, slot)) {
				fp.lifecycle.endLifetime(production);
				return false;
			}
			previousWasWord = true;
		} else {
			immutable litIndex = internCompiledLiteral(grammar, token.text);
			if (litIndex == uint.max || !emitCompiled(grammar, parse.grammar.OpCode.matchLiteral, litIndex)) {
				fp.lifecycle.endLifetime(production);
				return false;
			}
			previousWasWord = isMetaIdentChar(token.text[$ - 1]);
		}
	}
	if (!emitCompiled(grammar, parse.grammar.OpCode.halt)) {
		fp.lifecycle.endLifetime(production);
		return false;
	}
	production.metaCount = cast(uint) fp.dynarray.size(metaNames);
	if (!parseGoodTemplate(fp.string.slice(example.goodTemplate), fp.dynarray.slice(metaNames), production.goodParts, table, exampleIndex)) {
		fp.lifecycle.endLifetime(production);
		return false;
	}
	return fp.dynarray.pushBack(table.productions, production);
}

private bool parseGoodTemplate(const(char)[] text, const(const(char)[])[] metaNames, ref fp.dynarray.DynamicArray!GoodPart parts, ref FixitTable table, size_t exampleIndex) @trusted {
	size_t cursor = 0;
	size_t literalStart = 0;
	while (cursor < text.length) {
		if (text[cursor] == '$' && cursor + 1 < text.length && fp.string.ascii.isLetter(text[cursor + 1])) {
			if (cursor > literalStart) {
				GoodPart litPart;
				if (!cloneIntoField(litPart.literal, text[literalStart .. cursor]) || !fp.dynarray.pushBack(parts, litPart)) return false;
			}
			immutable nameStart = cursor + 1;
			cursor = nameStart;
			while (cursor < text.length && isMetaIdentChar(text[cursor])) ++cursor;
			const varName = text[nameStart .. cursor];
			uint foundSlot = uint.max;
			foreach (i; 0 .. metaNames.length) {
				if (metaNames[i] == varName) {
					foundSlot = cast(uint) i;
					break;
				}
			}
			if (foundSlot == uint.max) {
				cast(void) pushCompileFailure(table, exampleIndex, fp.pointer.notFound, VerifyFailureKind.unboundGoodVariable, "good template references unbound metavariable");
				return false;
			}
			if (!fp.dynarray.pushBack(parts, GoodPart(fp.string.String.init, foundSlot))) return false;
			literalStart = cursor;
			continue;
		}
		++cursor;
	}
	if (cursor > literalStart) {
		GoodPart tailPart;
		if (!cloneIntoField(tailPart.literal, text[literalStart .. cursor]) || !fp.dynarray.pushBack(parts, tailPart)) return false;
	}
	return true;
}

private bool compileFingerprint(ref const parse.grammar.CompiledGrammar grammar, ref FixitTable table, size_t exampleIndex, ref const FixitExample example) @trusted {
	const badText = fp.string.slice(example.badTemplate);
	const goodText = fp.string.slice(example.goodTemplate);
	parse.vm.FailureContext failure;
	if (parse.vm.captureBaseFailure(grammar, badText, failure)) {
		cast(void) pushCompileFailure(table, exampleIndex, fp.pointer.notFound, VerifyFailureKind.badExampleAccepted, "bad example parsed cleanly under base grammar");
		return false;
	}

	size_t prefix = 0;
	while (prefix < badText.length && prefix < goodText.length && badText[prefix] == goodText[prefix])
		++prefix;
	size_t suffix = 0;
	while (suffix < badText.length - prefix && suffix < goodText.length - prefix && badText[$ - 1 - suffix] == goodText[$ - 1 - suffix])
		++suffix;

	FingerprintEntry entry;
	entry.exampleIndex = exampleIndex;
	entry.relativeStart = cast(ptrdiff_t) prefix - cast(ptrdiff_t) failure.failureOffset;
	entry.deleteLength = badText.length - prefix - suffix;
	entry.ruleStack = failure.ruleStack;
	entry.ruleStackLength = failure.ruleStackLength;
	if (!cloneIntoField(entry.expectedText, failure.expectedText) || !cloneIntoField(entry.unexpectedText, failure.unexpectedText) || !cloneIntoField(entry.replacement, goodText[prefix .. goodText.length - suffix]) || !cloneIntoField(entry.code, fp.string.slice(example.code)) || !cloneIntoField(entry.message, fp.string.slice(example.message)) || !cloneIntoField(entry.fixTitle, fp.string.slice(example.fixTitle))) {
		fp.lifecycle.endLifetime(entry);
		return false;
	}
	return fp.dynarray.pushBack(table.fingerprints, entry);
}

private bool fingerprintsEqual(ref const FingerprintEntry left, ref const FingerprintEntry right) {
	if (left.ruleStackLength != right.ruleStackLength) return false;
	foreach (i; 0 .. left.ruleStackLength)
		if (left.ruleStack[i] != right.ruleStack[i]) return false;
	return fp.string.equal(left.expectedText, right.expectedText) && fp.string.equal(left.unexpectedText, right.unexpectedText);
}

private void checkFingerprintCollisions(ref const FixitTable table, ref VerifyReport report) @trusted {
	immutable count = fp.dynarray.size(table.fingerprints);
	foreach (i; 0 .. count) {
		foreach (j; i + 1 .. count) {
			if (fingerprintsEqual(table.fingerprints[i], table.fingerprints[j])) {
				cast(void) pushVerifyFailure(report, table.fingerprints[i].exampleIndex, table.fingerprints[j].exampleIndex, VerifyFailureKind.fingerprintCollision, "two Tier-1 examples share the same failure fingerprint");
			}
		}
	}
}

private std.typecons.Nullable!(fp.string.String) instantiateTemplate(const(char)[] templateText, ref const fp.dynarray.DynamicArray!MetaSample samples, ref bool missingBinding) @trusted {
	fp.string.String output;
	size_t cursor = 0;
	while (cursor < templateText.length) {
		if (templateText[cursor] == '$' && cursor + 1 < templateText.length && fp.string.ascii.isLetter(templateText[cursor + 1])) {
			immutable nameStart = cursor + 1;
			cursor = nameStart;
			while (cursor < templateText.length && isMetaIdentChar(templateText[cursor])) ++cursor;
			const varName = templateText[nameStart .. cursor];
			if (cursor < templateText.length && templateText[cursor] == ':') {
				++cursor;
				while (cursor < templateText.length && isMetaIdentChar(templateText[cursor])) ++cursor;
			}
			const(char)[] value = null;
			bool found = false;
			foreach (i; 0 .. fp.dynarray.size(samples)) {
				if (fp.string.equal(samples[i].name, varName)) {
					value = fp.string.slice(samples[i].sampleText);
					found = true;
					break;
				}
			}
			if (!found) {
				missingBinding = true;
				fp.string.free(output);
				return typeof(return).init;
			}
			if (!fp.string.append(output, value)) {
				fp.string.free(output);
				return typeof(return).init;
			}
			continue;
		}
		if (!fp.string.append(output, templateText[cursor .. cursor + 1])) {
			fp.string.free(output);
			return typeof(return).init;
		}
		++cursor;
	}
	return typeof(return)(output);
}

private void verifySingleExample(ref const parse.grammar.CompiledGrammar grammar, ref const FixitSet set, ref const FixitTable table, size_t exampleIndex, ref VerifyReport report) @trusted {
	const example = &set.examples[exampleIndex];
	bool missingBinding;
	missingBinding = false;
	std.typecons.Nullable!(fp.string.String) badSample;
	badSample = instantiateTemplate(fp.string.slice(example.badTemplate), example.samples, missingBinding);
	std.typecons.Nullable!(fp.string.String) goodSample;
	goodSample = instantiateTemplate(fp.string.slice(example.goodTemplate), example.samples, missingBinding);
	scope(exit) if (!badSample.isNull) fp.string.free(badSample.get);
	scope(exit) if (!goodSample.isNull) fp.string.free(goodSample.get);
	if (missingBinding || badSample.isNull || goodSample.isNull) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.missingSampleBinding, "metavariable lacks a sample binding for verification");
		return;
	}
	const badSlice = fp.string.slice(badSample.get);
	const goodSlice = fp.string.slice(goodSample.get);

	// 1. Base grammar must reject bad sample.
	parse.vm.FailureContext baseFailure;
	if (parse.vm.captureBaseFailure(grammar, badSlice, baseFailure)) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.badExampleAccepted, "bad sample parsed cleanly under base grammar");
		return;
	}

	// 2. Base grammar must accept good sample with zero errors.
	auto goodParse = parse.vm.parseDocument(grammar, goodSlice);
	scope(exit) parse.vm.free(goodParse);
	if (!goodParse.ok || goodParse.errorCount != 0) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.goodExampleRejected, "good sample failed to parse cleanly under base grammar");
		return;
	}

	// 3. Parsing bad sample with fix-its must trigger a quick-fix whose applied output equals good sample.
	auto badParse = parseWithFixits(grammar, table, badSlice);
	scope(exit) parse.vm.free(badParse);
	const diagEntities = parse.cst.diagnosticsOf(badParse.tree.store, badParse.tree.root);
	if (diagEntities.length == 0) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.fixitDidNotTrigger, "parsing bad sample produced no diagnostic");
		return;
	}
	const info = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(badParse.tree.store, diagEntities[0]);
	if (fp.dynarray.size(info.fixes) == 0) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.fixitDidNotTrigger, "diagnostic carried no quick-fix");
		return;
	}
	std.typecons.Nullable!(fp.string.String) fixed;
	fixed = applyTextEdits(badSlice, fp.dynarray.slice(info.fixes[0].edits));
	scope(exit) if (!fixed.isNull) fp.string.free(fixed.get);
	if (fixed.isNull || !fp.string.equal(fixed.get, goodSlice)) {
		cast(void) pushVerifyFailure(report, exampleIndex, fp.pointer.notFound, VerifyFailureKind.fixitOutputMismatch, "applying synthesized quick-fix did not produce good sample");
		return;
	}

	// 4. Verify no other Tier-2 production also matches this bad sample (ambiguity check).
	verifyTier2Uniqueness(grammar, table, exampleIndex, badSlice, report);
}

private void verifyTier2Uniqueness(ref const parse.grammar.CompiledGrammar grammar, ref const FixitTable table, size_t exampleIndex, const(char)[] badSlice, ref VerifyReport report) @trusted {
	foreach (i; 0 .. fp.dynarray.size(table.productions)) {
		const production = &table.productions[i];
		if (production.exampleIndex == exampleIndex) continue;
		size_t endOffset = 0;
		fp.dynarray.DynamicArray!(parse.cst.ParseEvent) probeEvents;
		scope(exit) fp.dynarray.free(probeEvents);
		parse.vm.MetaCapture[parse.vm.maxMetaCaptures] captures;
		if (parse.vm.executeSubprogram(grammar, badSlice, production.entryPc, 0, endOffset, probeEvents, captures) && endOffset == badSlice.length) {
			cast(void) pushVerifyFailure(report, exampleIndex, production.exampleIndex, VerifyFailureKind.fingerprintCollision, "two Tier-2 error productions match the same bad sample");
		}
	}
}

private parse.vm.ErrorProductionMatch tryTableErrorProduction(void* userData, ref const parse.grammar.CompiledGrammar grammar, const(char)[] source, ref const parse.vm.FailureContext context, ref fp.dynarray.DynamicArray!(parse.cst.ParseEvent) events) @trusted {
	parse.vm.ErrorProductionMatch result;
	const table = cast(const(FixitTable)*) userData;
	if (table is null) return result;

	size_t matchStart = context.ruleStartOffset;
	while (matchStart < source.length && isTemplateSpace(source[matchStart]))
		++matchStart;

	foreach (i; 0 .. fp.dynarray.size(table.productions)) {
		const production = &table.productions[i];
		fp.dynarray.DynamicArray!(parse.cst.ParseEvent) trialEvents;
		scope(exit) fp.dynarray.free(trialEvents);
		size_t endOffset = matchStart;
		parse.vm.MetaCapture[parse.vm.maxMetaCaptures] captures;
		if (!parse.vm.executeSubprogram(grammar, source, production.entryPc, matchStart, endOffset, trialEvents, captures))
			continue;
		if (endOffset <= matchStart) continue;

		// Preserve leading whitespace before matchStart losslessly as trivia.
		if (matchStart > context.ruleStartOffset)
			cast(void) fp.dynarray.pushBack(events, parse.cst.ParseEvent(cast(uint) context.ruleStartOffset, cast(uint) matchStart, parse.grammar.invalidRule, parse.grammar.invalidToken, parse.cst.EventKind.leafTrivia, parse.cst.NodeFlag.hasTrivia));
		foreach (j; 0 .. fp.dynarray.size(trialEvents))
			cast(void) fp.dynarray.pushBack(events, trialEvents[j]);

		result.matched = true;
		result.endOffset = endOffset;
		result.diagnostic = buildTier2Diagnostic(*production, source, matchStart, endOffset, captures);
		return result;
	}
	return result;
}

private parse.cst.DiagnosticInfo buildTier2Diagnostic(ref const ErrorProduction production, const(char)[] source, size_t startByte, size_t endByte, ref const parse.vm.MetaCapture[parse.vm.maxMetaCaptures] captures) @trusted {
	parse.cst.DiagnosticInfo info;
	info.startByte = startByte;
	info.endByte = endByte;
	info.severity = parse.cst.DiagnosticSeverity.error;
	cast(void) cloneIntoField(info.code, fp.string.slice(production.code));
	cast(void) cloneIntoField(info.message, fp.string.slice(production.message));

	fp.string.String spliced;
	foreach (i; 0 .. fp.dynarray.size(production.goodParts)) {
		const part = &production.goodParts[i];
		if (part.metaSlot == uint.max) {
			cast(void) fp.string.append(spliced, fp.string.slice(part.literal));
		} else if (part.metaSlot < parse.vm.maxMetaCaptures && captures[part.metaSlot].valid) {
			immutable span = captures[part.metaSlot];
			cast(void) fp.string.append(spliced, source[span.startByte .. span.endByte]);
		}
	}
	parse.cst.QuickFix fix;
	fix.preferred = true;
	cast(void) cloneIntoField(fix.title, fp.string.slice(production.fixTitle));
	parse.cst.TextEdit edit;
	edit.startByte = startByte;
	edit.endByte = endByte;
	edit.replacement = spliced;
	cast(void) fp.dynarray.pushBack(fix.edits, edit);
	cast(void) fp.dynarray.pushBack(info.fixes, fix);
	return info;
}

private bool matchTableFingerprint(void* userData, const(char)[] source, ref const parse.vm.FailureContext context, ref parse.cst.DiagnosticInfo diagnostic) @trusted {
	const table = cast(const(FixitTable)*) userData;
	if (table is null) return false;
	foreach (i; 0 .. fp.dynarray.size(table.fingerprints)) {
		const entry = &table.fingerprints[i];
		if (!contextMatchesFingerprint(context, *entry)) continue;
		immutable rawStart = cast(ptrdiff_t) context.failureOffset + entry.relativeStart;
		if (rawStart < 0) continue;
		immutable editStart = cast(size_t) rawStart;
		immutable editEnd = editStart + entry.deleteLength;
		if (editEnd > source.length) continue;

		fp.string.free(diagnostic.code);
		fp.string.free(diagnostic.message);
		fp.dynarray.clear(diagnostic.fixes);
		cast(void) cloneIntoField(diagnostic.code, fp.string.slice(entry.code));
		cast(void) cloneIntoField(diagnostic.message, fp.string.slice(entry.message));

		parse.cst.QuickFix fix;
		fix.preferred = true;
		cast(void) cloneIntoField(fix.title, fp.string.slice(entry.fixTitle));
		parse.cst.TextEdit edit;
		edit.startByte = editStart;
		edit.endByte = editEnd;
		cast(void) cloneIntoField(edit.replacement, fp.string.slice(entry.replacement));
		cast(void) fp.dynarray.pushBack(fix.edits, edit);
		cast(void) fp.dynarray.pushBack(diagnostic.fixes, fix);
		return true;
	}
	return false;
}

private bool contextMatchesFingerprint(ref const parse.vm.FailureContext context, ref const FingerprintEntry entry) {
	if (context.ruleStackLength != entry.ruleStackLength) return false;
	foreach (i; 0 .. entry.ruleStackLength)
		if (context.ruleStack[i] != entry.ruleStack[i]) return false;
	return fp.string.equal(entry.expectedText, context.expectedText) && fp.string.equal(entry.unexpectedText, context.unexpectedText);
}


// --- tests -------------------------------------------------------------------

version(unittest) static import parse.peg;

@system unittest {
	// DOIR dogfooding: `x = 1`, `x := 1`, `fn f(x: i32) -> i32 { ... }`, and unclosed call `foo(` all self-verify and splice exact trivia/comments verbatim!
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");

	// Part A: Plain DOIR with Tier-2 examples (`x = 1`, `x := 1`, `fn f(x: i32) -> i32 { ... }`).
	parse.grammar.Grammar doirGrammar;
	scope(exit) parse.grammar.free(doirGrammar);
	auto baseLoaded = parse.peg.parsePegInto(doirGrammar, doirPeg);
	scope(exit) parse.peg.free(baseLoaded);
	assert(baseLoaded.ok, "doir.peg loads");
	auto helperLoaded = parse.peg.parsePegInto(doirGrammar, "ParameterList <- (parameter (',' _ parameter)*)?\n");
	scope(exit) parse.peg.free(helperLoaded);
	assert(helperLoaded.ok, "ParameterList helper loads");
	auto doirCompiled = parse.grammar.compileGrammar(doirGrammar);
	scope(exit) parse.grammar.free(doirCompiled);
	assert(doirCompiled.ok, "doir.peg compiles");

	FixitSet doirSet;
	scope(exit) free(doirSet);
	immutable missingType = addExample(doirSet, "D001", "DOIR declarations require `: Type` (use `: _` to infer)", "Insert `: _` type annotation", "$name:Identifier = $value:Constant", "$name : _ = $value");
	assert(addSampleBinding(doirSet, missingType, "name", "x"), "bind name");
	assert(addSampleBinding(doirSet, missingType, "value", "1"), "bind value");

	immutable walrus = addExample(doirSet, "D002", "`:=` is DOIR+ syntax; plain DOIR uses `: _ =`", "Rewrite `:=` as `: _ =`", "$name:Identifier := $value:Constant", "$name : _ = $value");
	assert(addSampleBinding(doirSet, walrus, "name", "x"), "bind name");
	assert(addSampleBinding(doirSet, walrus, "value", "1"), "bind value");

	immutable fnSyntax = addExample(doirSet, "D003", "functions in DOIR are declarations: `name : (params) -> Return = { ... }`", "Rewrite as DOIR function declaration", "fn $name:Identifier($params:ParameterList) -> $ret:Type $body:Block", "$name : ($params) -> $ret = $body");
	assert(addSampleBinding(doirSet, fnSyntax, "name", "f"), "bind name");
	assert(addSampleBinding(doirSet, fnSyntax, "params", "x: i32"), "bind params");
	assert(addSampleBinding(doirSet, fnSyntax, "ret", "i32"), "bind ret");
	assert(addSampleBinding(doirSet, fnSyntax, "body", "{ y : i32 = 1; }"), "bind body");

	auto doirTable = compileFixits(doirCompiled, doirSet);
	scope(exit) free(doirTable);
	assert(doirTable.ok, "DOIR fix-its compile cleanly");
	auto doirReport = verifyFixits(doirCompiled, doirSet, doirTable);
	scope(exit) free(doirReport);
	assert(doirReport.ok, "all DOIR fix-its pass build-time self-verification");
	assert(doirReport.examplesVerified == 3, "all three DOIR examples verified");

	// Verify inner comment and formatting inside $body survive verbatim in the synthesized quick-fix!
	static immutable string fnWithComment = "fn add(a: i32, b: i32) -> i32 {\n\t/* preserve comment */\n\tresult : i32 = 1\n}";
	auto fnParsed = parseWithFixits(doirCompiled, doirTable, fnWithComment);
	scope(exit) parse.vm.free(fnParsed);
	assert(!fnParsed.ok, "fn syntax reports error");
	auto fnPrinted = parse.cst.printLossless(fnParsed.tree.store, fnParsed.tree.root);
	assert(!fnPrinted.isNull, "recovered fn CST prints");
	scope(exit) fp.string.free(fnPrinted.get);
	assert(fp.string.equal(fnPrinted.get, fnWithComment), "recovered fn CST is 100% lossless");
	const fnDiags = parse.cst.diagnosticsOf(fnParsed.tree.store, fnParsed.tree.root);
	assert(fnDiags.length == 1, "one fn diagnostic recorded in ECRS");
	const fnInfo = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(fnParsed.tree.store, fnDiags[0]);
	assert(fp.string.equal(fnInfo.code, "D003"), "Tier-2 fn diagnostic code matches");
	auto fnFixed = applyTextEdits(fnWithComment, fp.dynarray.slice(fnInfo.fixes[0].edits));
	assert(!fnFixed.isNull, "fn quick-fix applies");
	scope(exit) fp.string.free(fnFixed.get);
	assert(fp.string.equal(fnFixed.get, "add : (a: i32, b: i32) -> i32 = {\n\t/* preserve comment */\n\tresult : i32 = 1\n}"), "quick-fix splices original params and body comment verbatim");

	// Part B: DOIR+ Tier-1 failure fingerprint for unclosed call `foo(`.
	auto plusLoaded = parse.peg.parsePegInto(doirGrammar, doirPlusPeg);
	scope(exit) parse.peg.free(plusLoaded);
	assert(plusLoaded.ok, "doir_plus.peg extends doir.peg");
	parse.grammar.setStartRule(doirGrammar, parse.grammar.findRule(doirGrammar, "plus_program"));
	auto plusCompiled = parse.grammar.compileGrammar(doirGrammar);
	scope(exit) parse.grammar.free(plusCompiled);
	assert(plusCompiled.ok, "DOIR+ compiles");

	FixitSet plusSet;
	scope(exit) free(plusSet);
	assert(addExample(plusSet, "D004", "unclosed function call; expected `)`", "Insert `)`", "foo(", "foo()", FixitTier.fingerprint) == 0, "add unclosed call example");
	auto plusTable = compileFixits(plusCompiled, plusSet);
	scope(exit) free(plusTable);
	assert(plusTable.ok, "DOIR+ Tier-1 fingerprint compiles");
	auto plusReport = verifyFixits(plusCompiled, plusSet, plusTable);
	scope(exit) free(plusReport);
	assert(plusReport.ok, "unclosed call `foo(` Tier-1 fix-it passes build-time self-verification");
}

@system unittest {
	// Self-verification catches accepted bad examples, rejected good examples, and fingerprint collisions.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, "prog <- 'call' '(' ')' !.\n");
	scope(exit) parse.peg.free(loaded);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);

	FixitSet badSet;
	scope(exit) free(badSet);
	assert(addExample(badSet, "C1", "first", "fix 1", "call(", "call()", FixitTier.fingerprint) == 0, "first adds");
	assert(addExample(badSet, "C2", "collision", "fix 2", "call(", "call()", FixitTier.fingerprint) == 1, "second adds");
	assert(addExample(badSet, "C3", "good is broken", "fix 3", "call(", "call(", FixitTier.fingerprint) == 2, "third adds");
	auto table = compileFixits(compiled, badSet);
	scope(exit) free(table);
	auto report = verifyFixits(compiled, badSet, table);
	scope(exit) free(report);
	assert(!report.ok, "invalid and colliding examples fail verification");
	bool sawCollision = false;
	bool sawGoodRejected = false;
	foreach (i; 0 .. fp.dynarray.size(report.failures)) {
		if (report.failures[i].kind == VerifyFailureKind.fingerprintCollision) sawCollision = true;
		if (report.failures[i].kind == VerifyFailureKind.goodExampleRejected) sawGoodRejected = true;
	}
	assert(sawCollision, "collision detector catches duplicate failure fingerprints");
	assert(sawGoodRejected, "verifier catches good example that fails to parse cleanly");
}

@system unittest {
	// Declarative `@fixit` blocks written directly in `.peg` files (including `peg.peg` itself!) compile, self-verify, and synthesize quick-fixes with zero D fix-it boilerplate.
	static immutable string pegGrammarText = import("peg.peg");
	parse.grammar.Grammar pegGrammar;
	scope(exit) parse.grammar.free(pegGrammar);
	auto pegLoaded = parse.peg.parsePegInto(pegGrammar, pegGrammarText);
	scope(exit) parse.peg.free(pegLoaded);
	assert(pegLoaded.ok, "peg.peg loads cleanly");
	assert(pegLoaded.fixitsLoaded == 1, "peg.peg provides PEG001 declaratively");
	auto pegCompiled = parse.grammar.compileGrammar(pegGrammar);
	scope(exit) parse.grammar.free(pegCompiled);
	assert(pegCompiled.ok, "peg.peg compiles cleanly");

	auto pegTable = compileFixits(pegCompiled, pegGrammar.fixits);
	scope(exit) free(pegTable);
	assert(pegTable.ok, "peg.peg declarative @fixit compiles cleanly");
	auto pegReport = verifyFixits(pegCompiled, pegGrammar.fixits, pegTable);
	scope(exit) free(pegReport);
	assert(pegReport.ok, "peg.peg self-hosted PEG001 fix-it passes build-time self-verification");
	assert(pegReport.examplesVerified == 1, "one self-hosted peg.peg fix-it verified");

	static immutable string brokenPegRule = "greeting = 'hello' / 'hi'";
	auto fixedPeg = parseWithFixits(pegCompiled, pegTable, brokenPegRule);
	scope(exit) parse.vm.free(fixedPeg);
	assert(!fixedPeg.ok, "equals rule syntax reports error");
	const pegDiags = parse.cst.diagnosticsOf(fixedPeg.tree.store, fixedPeg.tree.root);
	assert(pegDiags.length == 1, "PEG001 emits one diagnostic");
	const pegInfo = ecrs.context.getComponent!(parse.cst.DiagnosticInfo)(fixedPeg.tree.store, pegDiags[0]);
	assert(fp.string.equal(pegInfo.code, "PEG001"), "PEG001 code matches");
	auto appliedPeg = applyTextEdits(brokenPegRule, fp.dynarray.slice(pegInfo.fixes[0].edits));
	assert(!appliedPeg.isNull, "PEG001 quick-fix applies");
	scope(exit) fp.string.free(appliedPeg.get);
	assert(fp.string.equal(appliedPeg.get, "greeting <- 'hello' / 'hi'"), "PEG001 rewrites `=` to `<-` preserving choice body");

	// Grammar combining Tier-1 and Tier-2 `@fixit` blocks directly inside `.peg`.
	static immutable string miniPeg =
		"prog <- ws stmt* !.\n" ~
		"stmt <- 'let' ws ident ws '=' ws num ws ';' ws\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@token\nnum <- [0-9]+\n" ~
		"@trivia\nws <- [ \\t\\r\\n]*\n" ~
		"@fixit(M001) {\n" ~
		"	bad:     \"let $name:ident := $value:num;\"\n" ~
		"	good:    \"let $name = $value;\"\n" ~
		"	message: \"use `=` instead of `:=`\"\n" ~
		"	title:   \"Replace `:=` with `=`\"\n" ~
		"	sample:  name = \"count\", value = \"1\"\n" ~
		"}\n" ~
		"@fixit(M002) {\n" ~
		"	tier:    fingerprint\n" ~
		"	bad:     \"let x = 1\"\n" ~
		"	good:    \"let x = 1;\"\n" ~
		"	message: \"missing trailing `;`\"\n" ~
		"	title:   \"Insert `;`\"\n" ~
		"}\n";

	parse.grammar.Grammar miniGrammar;
	scope(exit) parse.grammar.free(miniGrammar);
	auto miniLoaded = parse.peg.parsePegInto(miniGrammar, miniPeg);
	scope(exit) parse.peg.free(miniLoaded);
	assert(miniLoaded.ok, "mini .peg with inline Tier-1 and Tier-2 @fixit blocks loads");
	auto miniCompiled = parse.grammar.compileGrammar(miniGrammar);
	scope(exit) parse.grammar.free(miniCompiled);
	assert(miniCompiled.ok, "mini .peg compiles");

	auto miniTable = compileFixits(miniCompiled, miniGrammar.fixits);
	scope(exit) free(miniTable);
	assert(miniTable.ok, "inline .peg fix-its compile cleanly");
	auto miniReport = verifyFixits(miniCompiled, miniGrammar.fixits, miniTable);
	scope(exit) free(miniReport);
	assert(miniReport.ok, "inline Tier-1 and Tier-2 .peg fix-its self-verify cleanly");
	assert(miniReport.examplesVerified == 2, "both inline .peg fix-its verified");
}
