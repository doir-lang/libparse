/// Phase-1 typed CST binding generator (`parse.codegen`): reads a `parse.grammar.Grammar` (or `.peg` text) and emits a self-contained `-betterC` D module containing strongly-typed `RuleId` enums, layout verification, typed ECRS CST node wrapper structs, direct child accessors, and compile-time checked `@action(name)` registration helpers.
/// Runtime execution still runs through `parse.vm` and stores every node in `ecrs.context.Context`, preserving dynamic grammar extensibility while eliminating stringly-typed CST navigation and action wiring.
module parse.codegen;

static import fp.dynarray;
static import fp.string;
static import fp.string.ascii;
static import parse.grammar;
static import parse.peg;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Maximum expression traversal depth while collecting direct child rule references.
enum size_t maxCollectDepth = 64;

/// Whether generated per-rule child accessors include `@skipped` child rules.
enum TriviaAccessorMode : ubyte {
	skipTrivia, /// Omit `@skipped` child rules from per-rule child accessors (keeps navigation focused on syntax).
	includeTrivia, /// Emit child accessors for `@skipped` child rules as well.
}

/// Configuration for `generateDBindings` and `generateDBindingsFromPeg`.
struct CodegenOptions {
	const(char)[] moduleName = "generated.cst"; /// D `module` header name emitted at the top of the file.
	TriviaAccessorMode triviaAccessors = TriviaAccessorMode.skipTrivia; /// Whether `@skipped` child accessors are generated.
}


// --- generation API ----------------------------------------------------------

/// Generates a self-contained `-betterC` D source module providing strongly-typed `RuleId`s, ECRS CST wrapper structs, direct child accessors, layout verification, and `@action(name)` binding helpers for `grammar`.
/// Release the returned `fp.string.String` with `fp.string.free`.
///
/// Params:
///   grammar = Source grammar to generate bindings for.
///   options = Module naming and accessor generation options.
///
/// Returns: Newly allocated D source text, or null on invalid module name or allocation refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// static import parse.grammar;
/// static import parse.peg;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "@action(evalNum)\n@token\nnum <- [0-9]+\n");
/// scope(exit) parse.peg.free(loaded);
/// auto generated = generateDBindings(grammar, CodegenOptions("demo.cst"));
/// assert(!generated.isNull);
/// scope(exit) fp.string.free(generated.get);
/// assert(fp.string.contains(generated.get, "module demo.cst;", 0));
/// assert(fp.string.contains(generated.get, "struct NumNode", 0));
/// assert(fp.string.contains(generated.get, "struct ActionHandlers", 0));
/// ---
std.typecons.Nullable!(fp.string.String) generateDBindings(ref const parse.grammar.Grammar grammar, CodegenOptions options = CodegenOptions.init) @trusted {
	if (!isValidModuleName(options.moduleName)) return typeof(return).init;

	fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames;
	scope(exit) fp.dynarray.free(ruleEnumNames);
	fp.dynarray.DynamicArray!(fp.string.String) nodeTypeNames;
	scope(exit) fp.dynarray.free(nodeTypeNames);
	fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames;
	scope(exit) fp.dynarray.free(fieldEnumNames);
	if (!buildRuleIdentifiers(grammar, ruleEnumNames, nodeTypeNames)) return typeof(return).init;
	if (!buildFieldIdentifiers(grammar, fieldEnumNames)) return typeof(return).init;

	fp.string.String output;
	if (!emitHeaderAndHelpers(output, options.moduleName)) {
		fp.string.free(output);
		return typeof(return).init;
	}
	if (!emitRuleEnumAndVerify(output, grammar, ruleEnumNames)) {
		fp.string.free(output);
		return typeof(return).init;
	}
	if (!emitFieldEnum(output, grammar, fieldEnumNames)) {
		fp.string.free(output);
		return typeof(return).init;
	}
	if (!emitNodeWrappers(output, grammar, options, ruleEnumNames, nodeTypeNames, fieldEnumNames)) {
		fp.string.free(output);
		return typeof(return).init;
	}
	if (!emitActionBindings(output, grammar)) {
		fp.string.free(output);
		return typeof(return).init;
	}
	return typeof(return)(output);
}

/// Parses `pegSource` via `parse.peg.parsePegInto` and generates typed D bindings in one step.
/// Release the returned `fp.string.String` with `fp.string.free`.
///
/// Params:
///   pegSource = UTF-8 `.peg` grammar text.
///   options = Module naming and accessor generation options.
///
/// Returns: Newly allocated D source text, or null on PEG parse error or allocation refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto generated = generateDBindingsFromPeg("prog <- item !.\n@token\nitem <- [a-z]+\n", CodegenOptions("mini.cst"));
/// assert(!generated.isNull);
/// scope(exit) fp.string.free(generated.get);
/// assert(fp.string.contains(generated.get, "struct ProgNode", 0));
/// assert(fp.string.contains(generated.get, "itemOf", 0));
/// ---
std.typecons.Nullable!(fp.string.String) generateDBindingsFromPeg(const(char)[] pegSource, CodegenOptions options = CodegenOptions.init) @trusted {
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, pegSource);
	scope(exit) parse.peg.free(loaded);
	if (!loaded.ok) return typeof(return).init;
	return generateDBindings(grammar, options);
}


// --- helpers: identifier sanitization ----------------------------------------

private bool isValidModuleName(const(char)[] moduleName) {
	if (moduleName.length == 0) return false;
	bool segmentStart = true;
	foreach (byteValue; moduleName) {
		if (byteValue == '.') {
			if (segmentStart) return false;
			segmentStart = true;
			continue;
		}
		if (segmentStart) {
			if (!fp.string.ascii.isLetter(byteValue) && byteValue != '_') return false;
			segmentStart = false;
		} else if (!fp.string.ascii.isLetter(byteValue) && !fp.string.ascii.isDigit(byteValue) && byteValue != '_') {
			return false;
		}
	}
	return !segmentStart;
}

private bool isDKeyword(const(char)[] word) {
	static immutable string[106] keywords = [
		"abstract", "alias", "align", "asm", "assert", "auto", "body", "bool",
		"break", "byte", "case", "cast", "catch", "cdouble", "cent", "cfloat",
		"char", "class", "const", "continue", "creal", "dchar", "debug", "default",
		"delegate", "delete", "deprecated", "do", "double", "else", "enum", "export",
		"extern", "false", "final", "finally", "float", "for", "foreach",
		"foreach_reverse", "function", "goto", "idouble", "if", "ifloat",
		"immutable", "import", "in", "inout", "int", "interface", "invariant",
		"ireal", "is", "lazy", "long", "macro", "mixin", "module", "new",
		"nothrow", "null", "out", "override", "package", "pragma", "private",
		"protected", "public", "pure", "real", "ref", "return", "scope", "shared",
		"short", "static", "struct", "super", "switch", "synchronized", "template",
		"this", "throw", "true", "try", "typeid", "typeof", "ubyte", "ucent",
		"uint", "ulong", "union", "unittest", "ushort", "version", "void",
		"wchar", "while", "with", "__FILE__", "__LINE__", "__MODULE__",
		"__FUNCTION__", "__PRETTY_FUNCTION__", "__traits",
	];
	foreach (keyword; keywords)
		if (word == keyword) return true;
	return false;
}

private bool appendIdentifier(ref fp.string.String target, const(char)[] raw, bool pascalCase) @trusted {
	bool upperNext = pascalCase;
	bool wroteAny = false;
	foreach (byteValue; raw) {
		if (byteValue == '_' || byteValue == '.' || byteValue == '-') {
			if (wroteAny) upperNext = true;
			continue;
		}
		if (!fp.string.ascii.isLetter(byteValue) && !fp.string.ascii.isDigit(byteValue)) continue;
		if (!wroteAny && fp.string.ascii.isDigit(byteValue)) {
			if (!fp.string.append(target, pascalCase ? "Rule" : "rule")) return false;
			wroteAny = true;
		}
		char emitted = byteValue;
		if (upperNext) {
			emitted = fp.string.ascii.toUpper(byteValue);
			upperNext = false;
		} else if (!wroteAny && !pascalCase) {
			emitted = fp.string.ascii.toLower(byteValue);
		}
		if (!fp.string.append(target, emitted)) return false;
		wroteAny = true;
	}
	if (!wroteAny) {
		if (!fp.string.append(target, pascalCase ? "Underscore" : "underscore")) return false;
	}
	if (!pascalCase && isDKeyword(fp.string.slice(target))) {
		if (!fp.string.append(target, '_')) return false;
	}
	return true;
}

private bool appendDecimal(ref fp.string.String target, size_t value) @trusted {
	char[24] digits;
	size_t count = 0;
	size_t current = value;
	if (current == 0) return fp.string.append(target, '0');
	while (current > 0) {
		digits[count++] = cast(char)('0' + (current % 10));
		current /= 10;
	}
	foreach_reverse (i; 0 .. count)
		if (!fp.string.append(target, digits[i])) return false;
	return true;
}

private bool appendEscapedDString(ref fp.string.String target, const(char)[] text) @trusted {
	if (!fp.string.append(target, '"')) return false;
	foreach (byteValue; text) {
		if (byteValue == '\\') {
			if (!fp.string.append(target, "\\\\")) return false;
		} else if (byteValue == '"') {
			if (!fp.string.append(target, "\\\"")) return false;
		} else if (byteValue == '\n') {
			if (!fp.string.append(target, "\\n")) return false;
		} else if (byteValue == '\r') {
			if (!fp.string.append(target, "\\r")) return false;
		} else if (byteValue == '\t') {
			if (!fp.string.append(target, "\\t")) return false;
		} else {
			if (!fp.string.append(target, byteValue)) return false;
		}
	}
	return fp.string.append(target, '"');
}

private bool containsName(ref const fp.dynarray.DynamicArray!(fp.string.String) list, const(char)[] candidate) @trusted {
	foreach (i; 0 .. fp.dynarray.size(list))
		if (fp.string.equal(list[i], candidate)) return true;
	return false;
}

private bool pushUniqueName(ref fp.dynarray.DynamicArray!(fp.string.String) list, const(char)[] raw, bool pascalCase, const(char)[] suffix) @trusted {
	fp.string.String base;
	scope(exit) fp.string.free(base);
	if (!appendIdentifier(base, raw, pascalCase)) return false;
	if (suffix.length > 0 && !fp.string.append(base, suffix)) return false;

	fp.string.String candidate;
	if (!fp.string.append(candidate, fp.string.slice(base))) {
		fp.string.free(candidate);
		return false;
	}
	size_t disambiguator = 2;
	while (containsName(list, fp.string.slice(candidate))) {
		fp.string.free(candidate);
		candidate = fp.string.String.init;
		if (!fp.string.append(candidate, fp.string.slice(base)) || !appendDecimal(candidate, disambiguator)) {
			fp.string.free(candidate);
			return false;
		}
		disambiguator++;
	}
	return fp.dynarray.pushBack(list, candidate);
}

private bool buildRuleIdentifiers(ref const parse.grammar.Grammar grammar, ref fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames, ref fp.dynarray.DynamicArray!(fp.string.String) nodeBaseNames) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		const rawName = fp.string.slice(grammar.rules[i].name);
		if (!pushUniqueName(ruleEnumNames, rawName, false, null)) return false;
		if (!pushUniqueName(nodeBaseNames, rawName, true, null)) return false;
	}
	return true;
}

private bool buildFieldIdentifiers(ref const parse.grammar.Grammar grammar, ref fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.fields)) {
		const rawName = fp.string.slice(grammar.fields[i]);
		if (!pushUniqueName(fieldEnumNames, rawName, false, null)) return false;
	}
	return true;
}

private bool emitFieldEnum(ref fp.string.String output, ref const parse.grammar.Grammar grammar, ref const fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	immutable count = fp.dynarray.size(grammar.fields);
	if (count == 0) return true;
	if (!fp.string.append(output, "/// Strongly-typed named child field identifiers matching `CompiledGrammar.fields`.\nenum FieldId : parse.grammar.FieldId {\n")) return false;
	foreach (i; 0 .. count) {
		if (!fp.string.append(output, "\t") || !fp.string.append(output, fp.string.slice(fieldEnumNames[i])) || !fp.string.append(output, " = ") || !appendDecimal(output, i) || !fp.string.append(output, ",\n"))
			return false;
	}
	return fp.string.append(output, "}\n\n");
}


// --- helpers: emitting generated D sections ----------------------------------

private bool emitHeaderAndHelpers(ref fp.string.String output, const(char)[] moduleName) @trusted {
	if (!fp.string.append(output, "/// Generated typed ECRS CST bindings and action helpers for `")) return false;
	if (!fp.string.append(output, moduleName)) return false;
	if (!fp.string.append(output, "`.\nmodule ")) return false;
	if (!fp.string.append(output, moduleName)) return false;
	return fp.string.append(output,
		";\n\n" ~
		"static import ecrs.context;\n" ~
		"static import ecrs.registry;\n" ~
		"static import fp.dynarray;\n" ~
		"static import fp.string;\n" ~
		"static import parse.action;\n" ~
		"static import parse.cst;\n" ~
		"static import parse.grammar;\n\n" ~
		"@nogc nothrow:\n\n" ~
		"/// Returns true when `node` references a valid ECRS CST entity.\n" ~
		"bool isValid(NodeType)(NodeType node) {\n" ~
		"\treturn node.entity != ecrs.registry.invalidEntity;\n" ~
		"}\n\n" ~
		"/// Returns the half-open UTF-8 byte span of `node` in `store`.\n" ~
		"parse.cst.ByteSpan spanOf(NodeType)(ref const ecrs.context.Context store, NodeType node) @trusted {\n" ~
		"\treturn parse.cst.spanOf(store, node.entity);\n" ~
		"}\n\n" ~
		"/// Returns the exact UTF-8 source slice of `node` in `store`.\n" ~
		"const(char)[] textOf(NodeType)(ref const ecrs.context.Context store, ecrs.registry.EntityId root, NodeType node) @trusted {\n" ~
		"\treturn parse.cst.textOf(store, root, node.entity);\n" ~
		"}\n\n" ~
		"/// Downcasts `entity` to `NodeType` when its `ruleId` equals `expectedRule`.\n" ~
		"NodeType castNode(NodeType, RuleId expectedRule)(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {\n" ~
		"\tif (entity == ecrs.registry.invalidEntity) return NodeType.init;\n" ~
		"\tif (parse.cst.syntaxNodeOf(store, entity).ruleId != cast(parse.grammar.RuleId) expectedRule) return NodeType.init;\n" ~
		"\treturn NodeType(entity);\n" ~
		"}\n\n" ~
		"/// Returns the `occurrence`-th direct child of `parent` matching `expectedRule`.\n" ~
		"NodeType findChildNode(NodeType, RuleId expectedRule)(ref const ecrs.context.Context store, ecrs.registry.EntityId parent, size_t occurrence = 0) @trusted {\n" ~
		"\tif (parent == ecrs.registry.invalidEntity) return NodeType.init;\n" ~
		"\tsize_t seen = 0;\n" ~
		"\tforeach (child; parse.cst.childrenOf(store, parent)) {\n" ~
		"\t\tif (parse.cst.syntaxNodeOf(store, child).ruleId != cast(parse.grammar.RuleId) expectedRule) continue;\n" ~
		"\t\tif (seen == occurrence) return NodeType(child);\n" ~
		"\t\tseen++;\n" ~
		"\t}\n" ~
		"\treturn NodeType.init;\n" ~
		"}\n\n" ~
		"/// Counts direct children of `parent` matching `expectedRule`.\n" ~
		"size_t countChildNodes(RuleId expectedRule)(ref const ecrs.context.Context store, ecrs.registry.EntityId parent) @trusted {\n" ~
		"\tif (parent == ecrs.registry.invalidEntity) return 0;\n" ~
		"\tsize_t total = 0;\n" ~
		"\tforeach (child; parse.cst.childrenOf(store, parent)) {\n" ~
		"\t\tif (parse.cst.syntaxNodeOf(store, child).ruleId == cast(parse.grammar.RuleId) expectedRule) total++;\n" ~
		"\t}\n" ~
		"\treturn total;\n" ~
		"}\n\n" ~
		"/// Returns the `occurrence`-th non-trivia non-operator child entity inside a Pratt operator CST node.\n" ~
		"ecrs.registry.EntityId prattOperandAt(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ecrs.registry.EntityId parent, size_t occurrence) @trusted {\n" ~
		"\tif (parent == ecrs.registry.invalidEntity) return ecrs.registry.invalidEntity;\n" ~
		"\tsize_t seen = 0;\n" ~
		"\tforeach (child; parse.cst.childrenOf(store, parent)) {\n" ~
		"\t\timmutable childNode = parse.cst.syntaxNodeOf(store, child);\n" ~
		"\t\tif (childNode.kind == parse.cst.NodeKind.trivia) continue;\n" ~
		"\t\tif (childNode.ruleId == parse.grammar.invalidRule) continue;\n" ~
		"\t\tif (childNode.ruleId < fp.dynarray.size(grammar.rules) && grammar.rules[childNode.ruleId].role == parse.grammar.RuleRole.trivia) continue;\n" ~
		"\t\tif (seen == occurrence) return child;\n" ~
		"\t\tseen++;\n" ~
		"\t}\n" ~
		"\treturn ecrs.registry.invalidEntity;\n" ~
		"}\n\n"
	);
}

private bool emitRuleEnumAndVerify(ref fp.string.String output, ref const parse.grammar.Grammar grammar, ref const fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames) @trusted {
	immutable count = fp.dynarray.size(grammar.rules);
	if (!fp.string.append(output, "/// Strongly-typed rule identifiers matching `CompiledGrammar.rules`.\nenum RuleId : parse.grammar.RuleId {\n")) return false;
	foreach (i; 0 .. count) {
		if (!fp.string.append(output, "\t") || !fp.string.append(output, fp.string.slice(ruleEnumNames[i])) || !fp.string.append(output, " = ") || !appendDecimal(output, i) || !fp.string.append(output, ",\n"))
			return false;
	}
	if (!fp.string.append(output, "}\n\n/// Number of rules in the grammar.\nenum size_t ruleCount = ") || !appendDecimal(output, count) || !fp.string.append(output, ";\n\n"))
		return false;
	if (!fp.string.append(output, "/// Verifies that `compiled` matches the generated `RuleId` table layout.\nbool verifyCompiledLayout(ref const parse.grammar.CompiledGrammar compiled) @trusted {\n"))
		return false;
	if (count == 0)
		return fp.string.append(output, "\treturn fp.dynarray.size(compiled.rules) == 0;\n}\n\n");
	if (!fp.string.append(output, "\tif (fp.dynarray.size(compiled.rules) < ruleCount) return false;\n\tstatic immutable string[ruleCount] expectedNames = [\n"))
		return false;
	foreach (i; 0 .. count) {
		if (!fp.string.append(output, "\t\t") || !appendEscapedDString(output, fp.string.slice(grammar.rules[i].name)) || !fp.string.append(output, ",\n"))
			return false;
	}
	if (!fp.string.append(output,
		"\t];\n" ~
		"\tforeach (i, expectedName; expectedNames) {\n" ~
		"\t\tif (!fp.string.equal(compiled.rules[i].name, expectedName)) return false;\n" ~
		"\t}\n"
	)) return false;
	immutable fieldCount = fp.dynarray.size(grammar.fields);
	if (fieldCount > 0) {
		if (!fp.string.append(output, "\tif (fp.dynarray.size(compiled.fields) < ") || !appendDecimal(output, fieldCount) || !fp.string.append(output, ") return false;\n\tstatic immutable string[") || !appendDecimal(output, fieldCount) || !fp.string.append(output, "] expectedFields = [\n"))
			return false;
		foreach (i; 0 .. fieldCount) {
			if (!fp.string.append(output, "\t\t") || !appendEscapedDString(output, fp.string.slice(grammar.fields[i])) || !fp.string.append(output, ",\n"))
				return false;
		}
		if (!fp.string.append(output,
			"\t];\n" ~
			"\tforeach (i, expectedField; expectedFields) {\n" ~
			"\t\tif (!fp.string.equal(compiled.fields[i], expectedField)) return false;\n" ~
			"\t}\n"
		)) return false;
	}
	return fp.string.append(output, "\treturn true;\n}\n\n");
}

// bounded: depth is capped at `maxCollectDepth`
private bool collectDirectRuleRefs(ref const parse.grammar.Grammar grammar, parse.grammar.ExprId exprId, ref fp.dynarray.DynamicArray!(parse.grammar.RuleId) refs, size_t depth) @trusted {
	if (exprId == parse.grammar.invalidExpr || depth >= maxCollectDepth) return true;
	const node = grammar.expressions[exprId];
	final switch (node.kind) {
		case parse.grammar.ExprKind.empty:
		case parse.grammar.ExprKind.anyChar:
		case parse.grammar.ExprKind.literal:
		case parse.grammar.ExprKind.charClass:
		case parse.grammar.ExprKind.cut:
		case parse.grammar.ExprKind.labeledFail:
		case parse.grammar.ExprKind.lexicalHook:
		case parse.grammar.ExprKind.never:
		case parse.grammar.ExprKind.backref:
		case parse.grammar.ExprKind.layoutOp:
		case parse.grammar.ExprKind.failMessage:
		case parse.grammar.ExprKind.namedHook:
		case parse.grammar.ExprKind.reservedWord:
			return true;
		case parse.grammar.ExprKind.ruleRef:
			foreach (i; 0 .. fp.dynarray.size(refs))
				if (refs[i] == node.first) return true;
			return fp.dynarray.pushBack(refs, node.first);
		case parse.grammar.ExprKind.pratt:
			immutable atomRule = grammar.prattSpecs[node.first].atomRule;
			foreach (i; 0 .. fp.dynarray.size(refs))
				if (refs[i] == atomRule) return true;
			return fp.dynarray.pushBack(refs, atomRule);
		case parse.grammar.ExprKind.optional:
		case parse.grammar.ExprKind.zeroOrMore:
		case parse.grammar.ExprKind.oneOrMore:
		case parse.grammar.ExprKind.token:
		case parse.grammar.ExprKind.capture:
		case parse.grammar.ExprKind.contextScope:
		case parse.grammar.ExprKind.field:
			return collectDirectRuleRefs(grammar, node.first, refs, depth + 1);
		case parse.grammar.ExprKind.andPredicate:
		case parse.grammar.ExprKind.notPredicate:
			return true;
		case parse.grammar.ExprKind.recover:
			if (!collectDirectRuleRefs(grammar, node.first, refs, depth + 1)) return false;
			return collectDirectRuleRefs(grammar, node.third, refs, depth + 1);
		case parse.grammar.ExprKind.sequence:
		case parse.grammar.ExprKind.choice:
			foreach (i; 0 .. node.second) {
				if (!collectDirectRuleRefs(grammar, grammar.children[node.first + i], refs, depth + 1))
					return false;
			}
			return true;
	}
}

private struct FieldRefEntry {
	parse.grammar.FieldId fieldId = parse.grammar.invalidField;
	parse.grammar.RuleId targetRule = parse.grammar.invalidRule;
	bool homogeneousRule = false;
}

// bounded: depth is capped at `maxCollectDepth`
private bool collectDirectFields(ref const parse.grammar.Grammar grammar, parse.grammar.ExprId exprId, ref fp.dynarray.DynamicArray!FieldRefEntry fields, size_t depth) @trusted {
	if (exprId == parse.grammar.invalidExpr || depth >= maxCollectDepth) return true;
	const node = grammar.expressions[exprId];
	if (node.kind == parse.grammar.ExprKind.field) {
		const inner = grammar.expressions[node.first];
		immutable directRule = inner.kind == parse.grammar.ExprKind.ruleRef ? inner.first : parse.grammar.invalidRule;
		foreach (i; 0 .. fp.dynarray.size(fields)) {
			if (fields[i].fieldId == cast(parse.grammar.FieldId) node.second) {
				if (!fields[i].homogeneousRule || fields[i].targetRule != directRule) {
					fields[i].homogeneousRule = false;
					fields[i].targetRule = parse.grammar.invalidRule;
				}
				return true;
			}
		}
		return fp.dynarray.pushBack(fields, FieldRefEntry(cast(parse.grammar.FieldId) node.second, directRule, directRule != parse.grammar.invalidRule));
	}
	if (node.kind == parse.grammar.ExprKind.optional || node.kind == parse.grammar.ExprKind.zeroOrMore || node.kind == parse.grammar.ExprKind.oneOrMore || node.kind == parse.grammar.ExprKind.capture || node.kind == parse.grammar.ExprKind.contextScope)
		return collectDirectFields(grammar, node.first, fields, depth + 1);
	if (node.kind == parse.grammar.ExprKind.recover)
		return collectDirectFields(grammar, node.first, fields, depth + 1) && collectDirectFields(grammar, node.third, fields, depth + 1);
	if (node.kind == parse.grammar.ExprKind.sequence || node.kind == parse.grammar.ExprKind.choice) {
		foreach (i; 0 .. node.second)
			if (!collectDirectFields(grammar, grammar.children[node.first + i], fields, depth + 1)) return false;
	}
	return true;
}

private ubyte operatorArity(parse.grammar.OperatorKind kind) {
	if (kind == parse.grammar.OperatorKind.prefix || kind == parse.grammar.OperatorKind.postfix) return 1;
	if (kind == parse.grammar.OperatorKind.ternary) return 3;
	return 2;
}

private ubyte prattArityForRule(ref const parse.grammar.Grammar grammar, parse.grammar.RuleId ruleId) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.prattRuleOps)) {
		if (grammar.prattRuleOps[i].resultRuleId != ruleId) continue;
		return operatorArity(grammar.prattRuleOps[i].kind);
	}
	foreach (i; 0 .. fp.dynarray.size(grammar.prattOperators)) {
		if (grammar.prattOperators[i].resultRuleId != ruleId) continue;
		return operatorArity(grammar.prattOperators[i].kind);
	}
	return 0;
}

private bool appendParts(size_t count)(ref fp.string.String target, const(char)[][count] parts) @trusted {
	foreach (part; parts)
		if (!fp.string.append(target, part)) return false;
	return true;
}

private bool emitFieldAccessors(ref fp.string.String output, ref const parse.grammar.Grammar grammar, parse.grammar.RuleId ruleId, const(char)[] baseName, ref const fp.dynarray.DynamicArray!(parse.grammar.RuleId) emittedRules, ref const fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames, ref const fp.dynarray.DynamicArray!(fp.string.String) nodeBaseNames, ref const fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	fp.dynarray.DynamicArray!FieldRefEntry fields;
	scope(exit) fp.dynarray.free(fields);
	if (!collectDirectFields(grammar, grammar.rules[ruleId].bodyExpr, fields, 0)) return false;
	foreach (i; 0 .. fp.dynarray.size(fields)) {
		immutable entry = fields[i];
		const fieldEnum = fp.string.slice(fieldEnumNames[entry.fieldId]);
		bool collides = false;
		foreach (j; 0 .. fp.dynarray.size(emittedRules)) {
			if (fp.string.equal(ruleEnumNames[emittedRules[j]], fieldEnum)) {
				collides = true;
				break;
			}
		}
		const(char)[] fnSuffix = collides ? "FieldOf" : "Of";
		const(char)[] countSuffix = collides ? "FieldCountOf" : "CountOf";
		if (entry.homogeneousRule && entry.targetRule < fp.dynarray.size(nodeBaseNames)) {
			const targetBase = fp.string.slice(nodeBaseNames[entry.targetRule]);
			if (!appendParts(output, [
				"/// Returns the `occurrence`-th `", fieldEnum, "` field child (`", targetBase, "Node`) of `node`.\n",
				targetBase, "Node ", fieldEnum, fnSuffix, "(ref const ecrs.context.Context store, ", baseName, "Node node, size_t occurrence = 0) @trusted {\n",
				"\treturn ", targetBase, "Node(parse.cst.findChildByField(store, node.entity, cast(parse.grammar.FieldId) FieldId.", fieldEnum, ", occurrence));\n",
				"}\n\n",
			])) return false;
		} else {
			if (!appendParts(output, [
				"/// Returns the `occurrence`-th `", fieldEnum, "` field child entity of `node`.\n",
				"ecrs.registry.EntityId ", fieldEnum, fnSuffix, "(ref const ecrs.context.Context store, ", baseName, "Node node, size_t occurrence = 0) @trusted {\n",
				"\treturn parse.cst.findChildByField(store, node.entity, cast(parse.grammar.FieldId) FieldId.", fieldEnum, ", occurrence);\n",
				"}\n\n",
			])) return false;
		}
		if (!appendParts(output, [
			"/// Counts direct `", fieldEnum, "` field children of `node`.\n",
			"size_t ", fieldEnum, countSuffix, "(ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn parse.cst.countChildrenByField(store, node.entity, cast(parse.grammar.FieldId) FieldId.", fieldEnum, ");\n",
			"}\n\n",
		])) return false;
	}
	return true;
}

private bool emitChildAccessors(ref fp.string.String output, ref const parse.grammar.Grammar grammar, CodegenOptions options, parse.grammar.RuleId ruleId, const(char)[] baseName, ref const fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames, ref const fp.dynarray.DynamicArray!(fp.string.String) nodeBaseNames, ref const fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	fp.dynarray.DynamicArray!(parse.grammar.RuleId) childRefs;
	scope(exit) fp.dynarray.free(childRefs);
	if (!collectDirectRuleRefs(grammar, grammar.rules[ruleId].bodyExpr, childRefs, 0)) return false;
	fp.dynarray.DynamicArray!(parse.grammar.RuleId) emitted;
	scope(exit) fp.dynarray.free(emitted);
	foreach (i; 0 .. fp.dynarray.size(childRefs)) {
		immutable childRule = childRefs[i];
		if (options.triviaAccessors == TriviaAccessorMode.skipTrivia && grammar.rules[childRule].role == parse.grammar.RuleRole.trivia)
			continue;
		if (!fp.dynarray.pushBack(emitted, childRule)) return false;
		const childBase = fp.string.slice(nodeBaseNames[childRule]);
		const childEnum = fp.string.slice(ruleEnumNames[childRule]);
		if (!appendParts(output, [
			"/// Returns the `occurrence`-th `", childBase, "Node` child of `node`.\n",
			childBase, "Node ", childEnum, "Of(ref const ecrs.context.Context store, ", baseName, "Node node, size_t occurrence = 0) @trusted {\n",
			"\treturn findChildNode!(", childBase, "Node, RuleId.", childEnum, ")(store, node.entity, occurrence);\n",
			"}\n\n",
			"/// Counts direct `", childBase, "Node` children of `node`.\n",
			"size_t ", childEnum, "CountOf(ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn countChildNodes!(RuleId.", childEnum, ")(store, node.entity);\n",
			"}\n\n",
		])) return false;
	}
	return emitFieldAccessors(output, grammar, ruleId, baseName, emitted, ruleEnumNames, nodeBaseNames, fieldEnumNames);
}

private bool emitSingleNodeWrapper(ref fp.string.String output, ref const parse.grammar.Grammar grammar, CodegenOptions options, parse.grammar.RuleId ruleId, ref const fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames, ref const fp.dynarray.DynamicArray!(fp.string.String) nodeBaseNames, ref const fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	const baseName = fp.string.slice(nodeBaseNames[ruleId]);
	const enumName = fp.string.slice(ruleEnumNames[ruleId]);
	const rawName = fp.string.slice(grammar.rules[ruleId].name);
	if (!appendParts(output, [
		"/// Typed ECRS CST node handle for grammar rule `", rawName, "`.\n",
		"struct ", baseName, "Node {\n",
		"\tecrs.registry.EntityId entity = ecrs.registry.invalidEntity;\n",
		"}\n\n",
		"/// Downcasts `entity` to `", baseName, "Node`.\n",
		baseName, "Node as", baseName, "(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @trusted {\n",
		"\treturn castNode!(", baseName, "Node, RuleId.", enumName, ")(store, entity);\n",
		"}\n\n",
	])) return false;

	immutable arity = prattArityForRule(grammar, ruleId);
	if (arity == 1) {
		if (!appendParts(output, [
			"/// Returns the unary operand child entity of `node`.\n",
			"ecrs.registry.EntityId operandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 0);\n",
			"}\n\n",
		])) return false;
	} else if (arity == 2) {
		if (!appendParts(output, [
			"/// Returns the left operand child entity of `node`.\n",
			"ecrs.registry.EntityId leftOperandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 0);\n",
			"}\n\n",
			"/// Returns the right operand child entity of `node`.\n",
			"ecrs.registry.EntityId rightOperandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 1);\n",
			"}\n\n",
		])) return false;
	} else if (arity == 3) {
		if (!appendParts(output, [
			"/// Returns the first operand child entity of ternary `node`.\n",
			"ecrs.registry.EntityId firstOperandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 0);\n",
			"}\n\n",
			"/// Returns the second operand child entity of ternary `node`.\n",
			"ecrs.registry.EntityId secondOperandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 1);\n",
			"}\n\n",
			"/// Returns the third operand child entity of ternary `node`.\n",
			"ecrs.registry.EntityId thirdOperandOf(ref const parse.grammar.CompiledGrammar grammar, ref const ecrs.context.Context store, ", baseName, "Node node) @trusted {\n",
			"\treturn prattOperandAt(grammar, store, node.entity, 2);\n",
			"}\n\n",
		])) return false;
	}
	if (arity > 0 || grammar.rules[ruleId].role == parse.grammar.RuleRole.token || grammar.rules[ruleId].role == parse.grammar.RuleRole.trivia)
		return true;
	return emitChildAccessors(output, grammar, options, ruleId, baseName, ruleEnumNames, nodeBaseNames, fieldEnumNames);
}

private bool emitNodeWrappers(ref fp.string.String output, ref const parse.grammar.Grammar grammar, CodegenOptions options, ref const fp.dynarray.DynamicArray!(fp.string.String) ruleEnumNames, ref const fp.dynarray.DynamicArray!(fp.string.String) nodeTypeNames, ref const fp.dynarray.DynamicArray!(fp.string.String) fieldEnumNames) @trusted {
	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		if (!emitSingleNodeWrapper(output, grammar, options, cast(parse.grammar.RuleId) i, ruleEnumNames, nodeTypeNames, fieldEnumNames))
			return false;
	}
	return true;
}

private bool emitActionBindings(ref fp.string.String output, ref const parse.grammar.Grammar grammar) @trusted {
	fp.dynarray.DynamicArray!(fp.string.String) rawActions;
	scope(exit) fp.dynarray.free(rawActions);
	fp.dynarray.DynamicArray!(fp.string.String) fieldNames;
	scope(exit) fp.dynarray.free(fieldNames);

	foreach (i; 0 .. fp.dynarray.size(grammar.rules)) {
		const rule = &grammar.rules[i];
		if (rule.actionKind != parse.grammar.ActionKind.named || fp.string.size(rule.actionName) == 0) continue;
		const nameSlice = fp.string.slice(rule.actionName);
		if (containsName(rawActions, nameSlice)) continue;
		std.typecons.Nullable!(fp.string.String) copied;
		copied = fp.string.clone(nameSlice);
		if (copied.isNull) return false;
		fp.string.String owned = copied.get;
		if (!fp.dynarray.pushBack(rawActions, owned)) return false;
		if (!pushUniqueName(fieldNames, nameSlice, false, null)) return false;
	}
	if (fp.dynarray.size(rawActions) == 0) return true;

	if (!fp.string.append(output, "/// Compile-time checked handler table covering every `@action(name)` declared in the grammar.\nstruct ActionHandlers {\n")) return false;
	foreach (i; 0 .. fp.dynarray.size(fieldNames)) {
		if (!fp.string.append(output, "\tparse.action.ActionHandlerFn ") || !fp.string.append(output, fp.string.slice(fieldNames[i])) || !fp.string.append(output, " = null;\n"))
			return false;
	}
	if (!fp.string.append(output, "}\n\n/// Registers every non-null handler in `handlers` into `registry` under its exact `.peg` `@action(name)`.\nbool registerActionHandlers(ref parse.action.ActionRegistry registry, ref const ActionHandlers handlers, void* userData = null) @trusted {\n"))
		return false;
	foreach (i; 0 .. fp.dynarray.size(fieldNames)) {
		const field = fp.string.slice(fieldNames[i]);
		if (!fp.string.append(output, "\tif (handlers.") || !fp.string.append(output, field) || !fp.string.append(output, " !is null && !parse.action.registerAction(registry, ") || !appendEscapedDString(output, fp.string.slice(rawActions[i])) || !fp.string.append(output, ", handlers.") || !fp.string.append(output, field) || !fp.string.append(output, ", userData)) return false;\n"))
			return false;
	}
	return fp.string.append(output, "\treturn true;\n}\n");
}


// --- tests -------------------------------------------------------------------

version(unittest) static import fp.testing;

@system unittest {
	// Generates typed RuleId enum, ECRS CST wrapper structs, direct child accessors, Pratt operand accessors, and `@action` handler struct cleanly.
	static immutable string calcPeg =
		"@action(calc.pass)\nprog <- ws expr ws !.\n" ~
		"@pratt\n@action(calc.pass)\nexpr <- primary\n" ~
		"  -- unary:\n" ~
		"  @action(calc.neg)\n  | prefix neg <- '-'\n" ~
		"  -- additive:\n" ~
		"  @action(calc.add)\n  | left add <- '+'\n" ~
		"primary <- '(' ws expr ws ')' / num\n" ~
		"@token\n@action(calc.num)\nnum <- [0-9]+\n" ~
		"@skipped\nws <- [ \\t]*\n";

	auto generated = generateDBindingsFromPeg(calcPeg, CodegenOptions("calc.cst"));
	assert(!generated.isNull, "bindings generate cleanly from Pratt + @action PEG");
	scope(exit) fp.string.free(generated.get);

	const code = fp.string.slice(generated.get);
	assert(fp.string.contains(code, "module calc.cst;", 0), "module header emitted");
	assert(fp.string.contains(code, "enum RuleId : parse.grammar.RuleId", 0), "RuleId enum emitted");
	assert(fp.string.contains(code, "bool verifyCompiledLayout", 0), "layout verifier emitted");
	assert(fp.string.contains(code, "struct ProgNode", 0), "ProgNode emitted");
	assert(fp.string.contains(code, "ExprNode exprOf(", 0), "direct syntax child accessor emitted");
	assert(!fp.string.contains(code, "WsNode wsOf(", 0), "trivia child accessor skipped by default");
	assert(fp.string.contains(code, "operandOf(", 0), "unary Pratt operandOf emitted");
	assert(fp.string.contains(code, "leftOperandOf(", 0), "binary Pratt leftOperandOf emitted");
	assert(fp.string.contains(code, "rightOperandOf(", 0), "binary Pratt rightOperandOf emitted");
	assert(fp.string.contains(code, "struct ActionHandlers", 0), "ActionHandlers struct emitted");
	assert(fp.string.contains(code, "calcPass = null;", 0), "dotted @action name sanitized to camelCase field");
	assert(fp.string.contains(code, "registerAction(registry, \"calc.add\"", 0), "exact @action string preserved in registerActionHandlers");
}

@system unittest {
	// Handles D keyword collisions (`function`, `in`, `export`), underscore-only rule (`_`), real `doir.peg`, invalid module names, and allocation refusals.
	static immutable string doirPeg = import("doir.peg");
	auto doirGen = generateDBindingsFromPeg(doirPeg, CodegenOptions("doir.cst"));
	assert(!doirGen.isNull, "bindings generate cleanly for real doir.peg");
	scope(exit) fp.string.free(doirGen.get);
	assert(fp.string.contains(doirGen.get, "underscore =", 0), "underscore-only rule `_` sanitized cleanly");
	assert(fp.string.contains(doirGen.get, "struct AssignmentNode", 0), "DOIR AssignmentNode emitted");

	auto kwGen = generateDBindingsFromPeg("function <- in export\nin <- 'in'\nexport <- 'export'\n", CodegenOptions("kw.cst"));
	assert(!kwGen.isNull, "D keyword rules sanitize cleanly");
	scope(exit) fp.string.free(kwGen.get);
	assert(fp.string.contains(kwGen.get, "function_ = 0,", 0), "D keyword `function` escapes with trailing underscore");
	assert(fp.string.contains(kwGen.get, "in_ = 1,", 0), "D keyword `in` escapes with trailing underscore");
	assert(fp.string.contains(kwGen.get, "export_ = 2,", 0), "D keyword `export` escapes with trailing underscore");

	const badMod = generateDBindingsFromPeg("a <- 'a'\n", CodegenOptions("123.bad"));
	assert(badMod.isNull, "invalid module name rejected");

	parse.grammar.Grammar small;
	scope(exit) parse.grammar.free(small);
	auto loaded = parse.peg.parsePegInto(small, "a <- 'a'\n");
	scope(exit) parse.peg.free(loaded);
	foreach (budget; 0 .. 8) {
		immutable previous = fp.testing.limitAllocations(budget);
		auto partial = generateDBindings(small, CodegenOptions("small.cst"));
		fp.testing.restoreAllocator(previous);
		if (!partial.isNull) fp.string.free(partial.get);
	}
}

@system unittest {
	// Emits `FieldId` enum, typed/untyped field accessors, layout checks for fields, and ternary Pratt operand accessors.
	static immutable string fieldPeg =
		"@default_skip(ws)\n" ~
		"prog <- stmt+ !.\n" ~
		"stmt <- target:ident '=' value:expr ';' (tag:ident)*\n" ~
		"@pratt\n" ~
		"expr <- primary\n" ~
		"  -- ternary:\n" ~
		"  | ternary cond <- '?' expr ':'\n" ~
		"  -- additive:\n" ~
		"  | left add <- '+'\n" ~
		"primary <- ident / num\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@token\nnum <- [0-9]+\n" ~
		"@skipped\nws <- [ \\t\\r\\n]*\n";

	auto generated = generateDBindingsFromPeg(fieldPeg, CodegenOptions("fields.cst"));
	assert(!generated.isNull, "bindings generate cleanly for fields and ternary Pratt");
	scope(exit) fp.string.free(generated.get);

	const code = fp.string.slice(generated.get);
	assert(fp.string.contains(code, "enum FieldId : parse.grammar.FieldId", 0), "FieldId enum emitted");
	assert(fp.string.contains(code, "target = 0,", 0), "target field id emitted");
	assert(fp.string.contains(code, "value = 1,", 0), "value field id emitted");
	assert(fp.string.contains(code, "tag = 2,", 0), "tag field id emitted");
	assert(fp.string.contains(code, "IdentNode targetOf(", 0), "typed single-target field accessor emitted");
	assert(fp.string.contains(code, "ExprNode valueOf(", 0), "typed expr field accessor emitted");
	assert(fp.string.contains(code, "tagCountOf(", 0), "field count helper emitted");
	assert(fp.string.contains(code, "firstOperandOf(", 0), "ternary Pratt firstOperandOf emitted");
	assert(fp.string.contains(code, "secondOperandOf(", 0), "ternary Pratt secondOperandOf emitted");
	assert(fp.string.contains(code, "thirdOperandOf(", 0), "ternary Pratt thirdOperandOf emitted");
	assert(fp.string.contains(code, "expectedFields", 0), "verifyCompiledLayout checks field table layout");
}
