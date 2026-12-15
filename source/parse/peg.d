/// Self-contained PEG grammar text loader supporting standard PEG syntax, Unicode character classes, grammar extension merging, and libparse cut (`^`) and recovery (`~label(...)`) extensions.
module parse.peg;

static import fp.dynarray;
static import fp.string;
static import fp.string.ascii;
static import fp.string.utf;
static import parse.grammar;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum recursive descent depth while parsing PEG grammar text.
enum size_t maxPegDepth = 64;

/// Maximum input byte length accepted by `parsePegInto`.
enum size_t maxPegSourceSize = 4 * 1024 * 1024;

/// Result of parsing a PEG grammar text into a `parse.grammar.Grammar`.
/// Release `errorMessage` with `free`.
struct PegLoadResult {
	fp.string.String errorMessage; /// Owned error message when `ok` is false.
	size_t errorOffset = 0; /// Byte offset in the PEG source where an error occurred.
	size_t rulesLoaded = 0; /// Number of rule definitions loaded from this source.
	bool ok = false; /// True if the PEG source parsed cleanly without error or allocation refusal.
}


// --- lifecycle and loading ---------------------------------------------------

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

/// Parses PEG grammar text `source` into `grammar`, adding or updating rules and preserving any rules already present.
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
	if (source.length > maxPegSourceSize) {
		setLoadError(result, 0, "PEG source exceeds maximum size");
		return result;
	}
	PegCursor cursor = PegCursor(&grammar, source, 0, 0, false);
	skipSpacing(cursor);
	while (cursor.offset < source.length && !cursor.failed) {
		if (!parseRuleDefinition(cursor, result)) break;
		result.rulesLoaded += 1;
		skipSpacing(cursor);
	}
	if (!cursor.failed && result.rulesLoaded == 0) {
		setLoadError(result, cursor.offset, "PEG source defines no rules");
		return result;
	}
	result.ok = !cursor.failed;

	assert(parse.grammar.validateInvariants(grammar), "grammar invariants hold after parsePegInto");
	return result;
}


// --- helpers -----------------------------------------------------------------

private struct RuleAttributes {
	parse.grammar.RuleRole role = parse.grammar.RuleRole.syntax;
	parse.grammar.DelimiterKind delimiter = parse.grammar.DelimiterKind.none;
	parse.grammar.TopLevelPolicy topLevel = parse.grammar.TopLevelPolicy.normal;
	bool hasRole = false;
	bool hasDelimiter = false;
	bool hasTopLevel = false;
}

private struct PegCursor {
	parse.grammar.Grammar* grammar;
	const(char)[] source;
	size_t offset;
	size_t depth;
	bool failed;
}

private void setLoadError(ref PegLoadResult result, size_t offset, const(char)[] message) {
	if (fp.string.size(result.errorMessage) > 0) return;
	result.errorOffset = offset;
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(message);
	if (!copied.isNull) result.errorMessage = copied.get;
}

private void failCursor(ref PegCursor cursor, ref PegLoadResult result, const(char)[] message) {
	cursor.failed = true;
	setLoadError(result, cursor.offset, message);
}

private bool isIdentStart(char character) {
	return fp.string.ascii.isLetter(character) || character == '_';
}

private bool isIdentContinue(char character) {
	return fp.string.ascii.isLetter(character) || fp.string.ascii.isDigit(character) || character == '_';
}

private void skipSpacing(ref PegCursor cursor) {
	while (cursor.offset < cursor.source.length) {
		immutable byteValue = cursor.source[cursor.offset];
		if (byteValue == ' ' || byteValue == '\t' || byteValue == '\r' || byteValue == '\n') {
			++cursor.offset;
			continue;
		}
		if (byteValue == '#') {
			while (cursor.offset < cursor.source.length && cursor.source[cursor.offset] != '\n' && cursor.source[cursor.offset] != '\r')
				++cursor.offset;
			continue;
		}
		break;
	}
}

private bool looksLikeRuleHeader(ref const PegCursor cursor) {
	PegCursor probe = PegCursor(null, cursor.source, cursor.offset, 0, false);
	skipSpacing(probe);
	if (probe.offset >= probe.source.length) return false;
	if (probe.source[probe.offset] == '@') return true;
	if (!isIdentStart(probe.source[probe.offset])) return false;
	while (probe.offset < probe.source.length && isIdentContinue(probe.source[probe.offset]))
		++probe.offset;
	skipSpacing(probe);
	return probe.offset + 1 < probe.source.length && probe.source[probe.offset] == '<' && probe.source[probe.offset + 1] == '-';
}

private const(char)[] readIdentifier(ref PegCursor cursor) {
	if (cursor.offset >= cursor.source.length || !isIdentStart(cursor.source[cursor.offset])) return null;
	immutable start = cursor.offset;
	while (cursor.offset < cursor.source.length && isIdentContinue(cursor.source[cursor.offset]))
		++cursor.offset;
	return cursor.source[start .. cursor.offset];
}

private bool parseAttributes(ref PegCursor cursor, ref PegLoadResult result, ref RuleAttributes attributes) {
	while (cursor.offset < cursor.source.length && cursor.source[cursor.offset] == '@') {
		++cursor.offset;
		const tag = readIdentifier(cursor);
		if (tag.length == 0) {
			failCursor(cursor, result, "expected annotation name after `@`");
			return false;
		}
		if (tag == "trivia") {
			attributes.role = parse.grammar.RuleRole.trivia;
			attributes.hasRole = true;
		} else if (tag == "token") {
			attributes.role = parse.grammar.RuleRole.token;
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
			failCursor(cursor, result, "unknown rule annotation");
			return false;
		}
		skipSpacing(cursor);
	}
	return true;
}

private bool parseRuleDefinition(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	RuleAttributes attributes;
	if (!parseAttributes(cursor, result, attributes)) return false;
	const name = readIdentifier(cursor);
	if (name.length == 0) {
		failCursor(cursor, result, "expected rule name");
		return false;
	}
	skipSpacing(cursor);
	if (cursor.offset + 1 >= cursor.source.length || cursor.source[cursor.offset] != '<' || cursor.source[cursor.offset + 1] != '-') {
		failCursor(cursor, result, "expected `<-` after rule name");
		return false;
	}
	cursor.offset += 2;
	immutable ruleId = parse.grammar.addRule(*cursor.grammar, name);
	if (ruleId == parse.grammar.invalidRule) {
		failCursor(cursor, result, "allocation refused while creating rule");
		return false;
	}
	if (cursor.grammar.startRule == parse.grammar.invalidRule)
		parse.grammar.setStartRule(*cursor.grammar, ruleId);
	if (attributes.hasRole) parse.grammar.setRuleRole(*cursor.grammar, ruleId, attributes.role);
	if (attributes.hasDelimiter) parse.grammar.setRuleDelimiter(*cursor.grammar, ruleId, attributes.delimiter);
	if (attributes.hasTopLevel) parse.grammar.setRuleTopLevel(*cursor.grammar, ruleId, attributes.topLevel);
	immutable bodyExpr = parseChoice(cursor, result);
	if (cursor.failed || bodyExpr == parse.grammar.invalidExpr) return false;
	parse.grammar.setRuleBody(*cursor.grammar, ruleId, bodyExpr);
	return true;
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parseChoice(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	if (cursor.depth >= maxPegDepth) {
		failCursor(cursor, result, "PEG expression nesting exceeds limit");
		return parse.grammar.invalidExpr;
	}
	++cursor.depth;
	scope(exit) --cursor.depth;

	fp.dynarray.DynamicArray!(parse.grammar.ExprId) alternatives;
	scope(exit) fp.dynarray.free(alternatives);
	immutable first = parseSequence(cursor, result);
	if (cursor.failed) return parse.grammar.invalidExpr;
	if (!fp.dynarray.pushBack(alternatives, first)) {
		failCursor(cursor, result, "allocation refused");
		return parse.grammar.invalidExpr;
	}
	while (true) {
		skipSpacing(cursor);
		if (cursor.offset >= cursor.source.length || cursor.source[cursor.offset] != '/') break;
		++cursor.offset;
		immutable branch = parseSequence(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		if (!fp.dynarray.pushBack(alternatives, branch)) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	immutable created = parse.grammar.exprChoice(*cursor.grammar, fp.dynarray.slice(alternatives));
	if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
	return created;
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parseSequence(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	fp.dynarray.DynamicArray!(parse.grammar.ExprId) items;
	scope(exit) fp.dynarray.free(items);
	while (!cursor.failed) {
		skipSpacing(cursor);
		if (cursor.offset >= cursor.source.length) break;
		immutable next = cursor.source[cursor.offset];
		if (next == '/' || next == ')') break;
		if (looksLikeRuleHeader(cursor)) break;
		immutable term = parsePrefix(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		if (!fp.dynarray.pushBack(items, term)) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	if (fp.dynarray.size(items) == 0) {
		immutable emptyId = parse.grammar.exprEmpty(*cursor.grammar);
		if (emptyId == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
		return emptyId;
	}
	immutable created = parse.grammar.exprSequence(*cursor.grammar, fp.dynarray.slice(items));
	if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
	return created;
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parsePrefix(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	skipSpacing(cursor);
	if (cursor.offset >= cursor.source.length) {
		failCursor(cursor, result, "unexpected end of PEG expression");
		return parse.grammar.invalidExpr;
	}
	immutable character = cursor.source[cursor.offset];
	if (character == '&' || character == '!') {
		++cursor.offset;
		immutable inner = parsePrefix(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		immutable created = character == '&' ? parse.grammar.exprAnd(*cursor.grammar, inner) : parse.grammar.exprNot(*cursor.grammar, inner);
		if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
		return created;
	}
	if (character == '^') {
		++cursor.offset;
		parse.grammar.LabelId label = parse.grammar.invalidLabel;
		const labelName = readIdentifier(cursor);
		if (labelName.length > 0) {
			label = parse.grammar.internLabel(*cursor.grammar, labelName);
			if (label == parse.grammar.invalidLabel) {
				failCursor(cursor, result, "allocation refused");
				return parse.grammar.invalidExpr;
			}
		}
		immutable created = parse.grammar.exprCut(*cursor.grammar, label);
		if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
		return created;
	}
	return parsePostfix(cursor, result);
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parsePostfix(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	auto current = parsePrimary(cursor, result);
	if (cursor.failed) return parse.grammar.invalidExpr;
	while (!cursor.failed && cursor.offset < cursor.source.length) {
		immutable next = cursor.source[cursor.offset];
		if (next == '*' || next == '+' || next == '?') {
			++cursor.offset;
			if (next == '*') current = parse.grammar.exprZeroOrMore(*cursor.grammar, current);
			else if (next == '+') current = parse.grammar.exprOneOrMore(*cursor.grammar, current);
			else current = parse.grammar.exprOptional(*cursor.grammar, current);
			if (current == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
			continue;
		}
		if (next == '~') {
			current = parseRecoverSuffix(cursor, result, current);
			continue;
		}
		break;
	}
	return current;
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parseRecoverSuffix(ref PegCursor cursor, ref PegLoadResult result, parse.grammar.ExprId bodyExpr) @trusted {
	++cursor.offset;
	const labelName = readIdentifier(cursor);
	parse.grammar.LabelId label = parse.grammar.invalidLabel;
	if (labelName.length > 0) {
		label = parse.grammar.internLabel(*cursor.grammar, labelName);
		if (label == parse.grammar.invalidLabel) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	parse.grammar.ExprId recovery = parse.grammar.exprEmpty(*cursor.grammar);
	if (recovery == parse.grammar.invalidExpr) {
		failCursor(cursor, result, "allocation refused");
		return parse.grammar.invalidExpr;
	}
	if (cursor.offset < cursor.source.length && cursor.source[cursor.offset] == '(') {
		++cursor.offset;
		recovery = parseChoice(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		skipSpacing(cursor);
		if (cursor.offset >= cursor.source.length || cursor.source[cursor.offset] != ')') {
			failCursor(cursor, result, "expected `)` closing recovery expression");
			return parse.grammar.invalidExpr;
		}
		++cursor.offset;
	}
	immutable created = parse.grammar.exprRecover(*cursor.grammar, bodyExpr, label, recovery);
	if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
	return created;
}

// bounded: cursor.depth is capped at `maxPegDepth`
private parse.grammar.ExprId parsePrimary(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	skipSpacing(cursor);
	if (cursor.offset >= cursor.source.length) {
		failCursor(cursor, result, "expected PEG primary expression");
		return parse.grammar.invalidExpr;
	}
	immutable character = cursor.source[cursor.offset];
	if (character == '(') {
		++cursor.offset;
		immutable inner = parseChoice(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		skipSpacing(cursor);
		if (cursor.offset >= cursor.source.length || cursor.source[cursor.offset] != ')') {
			failCursor(cursor, result, "unclosed `(` in PEG expression");
			return parse.grammar.invalidExpr;
		}
		++cursor.offset;
		return inner;
	}
	if (character == '.') {
		++cursor.offset;
		immutable anyId = parse.grammar.exprAnyChar(*cursor.grammar);
		if (anyId == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
		return anyId;
	}
	if (character == '\'' || character == '"') return parseStringLiteral(cursor, result, character);
	if (character == '[') return parseCharClass(cursor, result);
	const ruleName = readIdentifier(cursor);
	if (ruleName.length > 0) {
		immutable ruleId = parse.grammar.addRule(*cursor.grammar, ruleName);
		if (ruleId == parse.grammar.invalidRule) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
		immutable refId = parse.grammar.exprRuleRef(*cursor.grammar, ruleId);
		if (refId == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
		return refId;
	}
	failCursor(cursor, result, "unexpected character in PEG expression");
	return parse.grammar.invalidExpr;
}

private uint decodeHexDigits(ref PegCursor cursor, ref PegLoadResult result, size_t count) {
	if (cursor.offset + count > cursor.source.length) {
		failCursor(cursor, result, "truncated hex escape in PEG grammar");
		return 0;
	}
	uint value = 0;
	foreach (i; 0 .. count) {
		immutable digit = cursor.source[cursor.offset++];
		if (digit >= '0' && digit <= '9') value = (value << 4) | cast(uint)(digit - '0');
		else if (digit >= 'a' && digit <= 'f') value = (value << 4) | cast(uint)(10 + digit - 'a');
		else if (digit >= 'A' && digit <= 'F') value = (value << 4) | cast(uint)(10 + digit - 'A');
		else {
			failCursor(cursor, result, "invalid hex digit in PEG escape");
			return 0;
		}
	}
	return value;
}

private uint readEscapedCodepoint(ref PegCursor cursor, ref PegLoadResult result) {
	if (cursor.offset >= cursor.source.length) {
		failCursor(cursor, result, "unterminated escape in PEG grammar");
		return 0;
	}
	immutable escaped = cursor.source[cursor.offset++];
	switch (escaped) {
		case 'n':
			return '\n';
		case 'r':
			return '\r';
		case 't':
			return '\t';
		case 'v':
			return '\v';
		case 'f':
			return '\f';
		case 'a':
			return '\a';
		case 'b':
			return '\b';
		case '\\':
			return '\\';
		case '\'':
			return '\'';
		case '"':
			return '"';
		case '-':
			return '-';
		case ']':
			return ']';
		case '[':
			return '[';
		case 'x':
			return decodeHexDigits(cursor, result, 2);
		case 'u':
			return decodeHexDigits(cursor, result, 4);
		case 'U':
			return decodeHexDigits(cursor, result, 8);
		default:
			return cast(uint) escaped;
	}
}

private parse.grammar.ExprId parseStringLiteral(ref PegCursor cursor, ref PegLoadResult result, char quote) @trusted {
	++cursor.offset;
	fp.string.String literal;
	scope(exit) fp.string.free(literal);
	while (cursor.offset < cursor.source.length && cursor.source[cursor.offset] != quote) {
		if (cursor.source[cursor.offset] == '\\') {
			++cursor.offset;
			immutable codepoint = readEscapedCodepoint(cursor, result);
			if (cursor.failed) return parse.grammar.invalidExpr;
			if (fp.string.utf.append(literal, codepoint) != fp.string.utf.EncodeError.none) {
				failCursor(cursor, result, "allocation refused");
				return parse.grammar.invalidExpr;
			}
			continue;
		}
		immutable decoded = fp.string.utf.decode(cursor.source, cursor.offset);
		immutable unit = decoded.valid ? decoded.codepoint : fp.string.utf.replacementCharacter;
		if (fp.string.utf.append(literal, unit) != fp.string.utf.EncodeError.none) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	if (cursor.offset >= cursor.source.length || cursor.source[cursor.offset] != quote) {
		failCursor(cursor, result, "unterminated string literal in PEG grammar");
		return parse.grammar.invalidExpr;
	}
	++cursor.offset;
	immutable created = parse.grammar.exprLiteral(*cursor.grammar, fp.string.slice(literal));
	if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
	return created;
}

private uint readClassAtom(ref PegCursor cursor, ref PegLoadResult result) {
	if (cursor.source[cursor.offset] == '\\') {
		++cursor.offset;
		return readEscapedCodepoint(cursor, result);
	}
	immutable decoded = fp.string.utf.decode(cursor.source, cursor.offset);
	return decoded.valid ? decoded.codepoint : fp.string.utf.replacementCharacter;
}

private parse.grammar.ExprId parseCharClass(ref PegCursor cursor, ref PegLoadResult result) @trusted {
	++cursor.offset;
	parse.grammar.NegationMode negation = parse.grammar.NegationMode.positive;
	if (cursor.offset < cursor.source.length && cursor.source[cursor.offset] == '^') {
		negation = parse.grammar.NegationMode.negated;
		++cursor.offset;
	}
	fp.dynarray.DynamicArray!(uint[2]) ranges;
	scope(exit) fp.dynarray.free(ranges);
	while (cursor.offset < cursor.source.length && cursor.source[cursor.offset] != ']') {
		immutable low = readClassAtom(cursor, result);
		if (cursor.failed) return parse.grammar.invalidExpr;
		uint high = low;
		if (cursor.offset + 1 < cursor.source.length && cursor.source[cursor.offset] == '-' && cursor.source[cursor.offset + 1] != ']') {
			++cursor.offset;
			high = readClassAtom(cursor, result);
			if (cursor.failed) return parse.grammar.invalidExpr;
			if (high < low) {
				failCursor(cursor, result, "reversed range in PEG character class");
				return parse.grammar.invalidExpr;
			}
		}
		if (!fp.dynarray.pushBack(ranges, [low, high])) {
			failCursor(cursor, result, "allocation refused");
			return parse.grammar.invalidExpr;
		}
	}
	if (cursor.offset >= cursor.source.length || cursor.source[cursor.offset] != ']') {
		failCursor(cursor, result, "unterminated character class in PEG grammar");
		return parse.grammar.invalidExpr;
	}
	++cursor.offset;
	if (fp.dynarray.size(ranges) > parse.grammar.maxCharClassRanges) {
		failCursor(cursor, result, "character class exceeds range limit");
		return parse.grammar.invalidExpr;
	}
	immutable created = parse.grammar.exprCharClass(*cursor.grammar, fp.dynarray.slice(ranges), negation);
	if (created == parse.grammar.invalidExpr) failCursor(cursor, result, "allocation refused");
	return created;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	// Standard PEG syntax, cut/recovery extensions, annotations, and extension merging all parse cleanly.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string basePeg = "# base\n@top\nstmt <- 'let' ^missing_name ident '=' expr~missing_expr('0') ';'\n@token\nident <- [a-zA-Z_][a-zA-Z0-9_]*\nexpr <- ident / [0-9]+\n";
	auto first = parsePegInto(grammar, basePeg);
	scope(exit) free(first);
	assert(first.ok, "base PEG grammar loads cleanly");
	assert(first.rulesLoaded == 3, "three rules loaded");
	immutable stmtRule = parse.grammar.findRule(grammar, "stmt");
	assert(stmtRule != parse.grammar.invalidRule, "stmt rule exists");
	assert(grammar.rules[stmtRule].topLevel == parse.grammar.TopLevelPolicy.topLevelItem, "@top annotation sets topLevelItem");

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "loaded PEG grammar compiles cleanly");
}

@system unittest {
	// Real DOIR and DOIR+ grammar fixtures parse and compile cleanly together.
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");

	parse.grammar.Grammar doirGrammar;
	scope(exit) parse.grammar.free(doirGrammar);
	auto baseLoaded = parsePegInto(doirGrammar, doirPeg);
	scope(exit) free(baseLoaded);
	assert(baseLoaded.ok, "doir.peg fixture parses cleanly");
	assert(baseLoaded.rulesLoaded >= 20, "doir.peg defines all expected rules");
	auto doirCompiled = parse.grammar.compileGrammar(doirGrammar);
	scope(exit) parse.grammar.free(doirCompiled);
	assert(doirCompiled.ok, "doir.peg compiles cleanly");

	auto plusLoaded = parsePegInto(doirGrammar, doirPlusPeg);
	scope(exit) free(plusLoaded);
	assert(plusLoaded.ok, "doir_plus.peg extends doir.peg cleanly");
	immutable plusStart = parse.grammar.findRule(doirGrammar, "plus_program");
	assert(plusStart != parse.grammar.invalidRule, "plus_program rule exists after extension");
	parse.grammar.setStartRule(doirGrammar, plusStart);
	auto plusCompiled = parse.grammar.compileGrammar(doirGrammar);
	scope(exit) parse.grammar.free(plusCompiled);
	assert(plusCompiled.ok, "extended DOIR+ grammar compiles cleanly");
}

@system unittest {
	// Malformed PEG grammars report clean errors without crashing.
	static immutable string[4] badInputs = [
		"rule <- 'unterminated",
		"rule <- [z-a]",
		"rule <- ( 'a'",
		"rule 'missing arrow'",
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
