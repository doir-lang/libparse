/// End-to-end dogfooding suite for `libparse` against copied DOIR (`doir.peg`) and DOIR+ (`doir_plus.peg`) fixtures, testing lossless round-trips, ECRS custom-component survival across incremental edits, partial-tree recovery, self-verified fix-its, and seeded randomized inputs.
module dogfood_doir;

static import diagnose.render;
static import ecrs.context;
static import ecrs.registry;
static import ecrs.tree;
static import fp.algorithms;
static import fp.dynarray;
static import fp.string;
static import fp.testing;
static import fp.tree;
static import parse.cst;
static import parse.editor;
static import parse.fixit;
static import parse.grammar;
static import parse.peg;
static import parse.vm;

@nogc nothrow:

version(unittest) {
	private struct UserTag {
		uint marker;
	}
}

@system unittest {
	// Real DOIR+ program with pipes, backtick infix, function literals, Unicode identifiers, comments, embedded language blocks, and multi-quote raw strings parses cleanly and round-trips losslessly.
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto baseLoaded = parse.peg.parsePegInto(grammar, doirPeg);
	scope(exit) parse.peg.free(baseLoaded);
	assert(baseLoaded.ok, "doir.peg loads");
	auto plusLoaded = parse.peg.parsePegInto(grammar, doirPlusPeg);
	scope(exit) parse.peg.free(plusLoaded);
	assert(plusLoaded.ok, "doir_plus.peg extends doir.peg");

	immutable rawHook = parse.grammar.registerLexicalHook(grammar, "raw_string", &parse.grammar.matchMultiQuoteRawString);
	assert(parse.grammar.bindRuleToHook(grammar, "RawString", rawHook), "RawString binds to multi-quote lexical hook");
	parse.grammar.setStartRule(grammar, parse.grammar.findRule(grammar, "plus_program"));
	parse.grammar.setRuleDelimiter(grammar, parse.grammar.findRule(grammar, "plus_block"), parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleTopLevel(grammar, parse.grammar.findRule(grammar, "statement"), parse.grammar.TopLevelPolicy.topLevelItem);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "declaration"), parse.grammar.RuleRole.symbol);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.SemanticKind.comment);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.SemanticKind.comment);

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "DOIR+ grammar compiles");

	static immutable string program =
		"// DOIR+ sample\n" ~
		"language \"c\" { int raw() { return 0; } }\n" ~
		"banner : bytes = \"\"\"\"quotes \"\"\" inside\"\"\"\"\n" ~
		"add_one : (a: std.u64) -> std.u64 = (a: std.u64) -> std.u64 => {\n" ~
		"\ta `std.add` (1 : std.u64)\n" ~
		"}\n" ~
		"x := 5 : std.u64\n" ~
		"y := x |> add_one()\n";

	auto parsed = parse.vm.parseDocument(compiled, program);
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "full DOIR+ program parses with zero errors");
	assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "DOIR+ CST satisfies ECRS invariants");
	assert(fp.tree.validateInvariants(parse.cst.CstView(&parsed.tree.store), parsed.tree.root), "DOIR+ CST satisfies fp.tree invariants");

	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "DOIR+ CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, program), "DOIR+ CST prints verbatim");

	// Attach a custom ECRS component onto an untouched declaration entity and verify it survives incremental block reparsing!
	auto symbols = parse.editor.collectDocumentSymbols(compiled, parsed.tree.store, parsed.tree.root);
	scope(exit) fp.dynarray.free(symbols);
	assert(fp.dynarray.size(symbols) >= 3, "document symbols include banner, add_one, x, y");
	immutable bannerEntity = symbols[0].entity;
	assert(ecrs.context.setComponent!UserTag(parsed.tree.store, bannerEntity, UserTag(0xCAFE)), "attach custom ECRS component");

	immutable editPos = fp.string.find(program, "(1 : std.u64)", 0) + 1;
	parse.vm.IncrementalStats stats;
	immutable reparsed = parse.vm.parseIncremental(compiled, parsed.tree.store, parsed.tree.root, parse.cst.SourceEdit(editPos, editPos + 1, "42"), stats);
	assert(reparsed.ok, "incremental edit inside DOIR+ block succeeds");
	assert(!stats.fellBackToFull, "edit inside balanced plus_block stays incremental");
	assert(stats.reusedNodes > 0, "outer ECRS CST entities reused");
	const survivingTag = ecrs.context.findComponent!UserTag(parsed.tree.store, bannerEntity);
	assert(survivingTag !is null, "untouched entity keeps its EntityId and custom ECRS components across incremental reparse");
	assert(survivingTag.marker == 0xCAFE, "custom ECRS component payload preserved verbatim");

	// Declarative `@fixit` blocks loaded as a separate `.peg` overlay self-verify directly against `doir.peg`.
	parse.grammar.Grammar doirFixGrammar;
	scope(exit) parse.grammar.free(doirFixGrammar);
	auto doirBaseLoaded = parse.peg.parsePegInto(doirFixGrammar, doirPeg);
	scope(exit) parse.peg.free(doirBaseLoaded);
	assert(doirBaseLoaded.ok, "doir.peg loads for declarative fix-it overlay");
	static immutable string doirFixitsOverlay =
		"ParameterList <- (parameter (',' _ parameter)*)?\n" ~
		"@fixit(D001) {\n" ~
		"	bad:     \"$name:Identifier = $value:Constant\"\n" ~
		"	good:    \"$name : _ = $value\"\n" ~
		"	message: \"DOIR declarations require `: Type` (use `: _` to infer)\"\n" ~
		"	title:   \"Insert `: _` type annotation\"\n" ~
		"	sample:  name = \"x\", value = \"1\"\n" ~
		"}\n" ~
		"@fixit(D003) {\n" ~
		"	bad:     \"fn $name:Identifier($params:ParameterList) -> $ret:Type $body:Block\"\n" ~
		"	good:    \"$name : ($params) -> $ret = $body\"\n" ~
		"	message: \"functions in DOIR are declarations: `name : (params) -> Return = { ... }`\"\n" ~
		"	title:   \"Rewrite as DOIR function declaration\"\n" ~
		"	sample:  name = \"f\", params = \"x: i32\", ret = \"i32\", body = \"{ y : i32 = 1; }\"\n" ~
		"}\n";
	auto overlayLoaded = parse.peg.parsePegInto(doirFixGrammar, doirFixitsOverlay);
	scope(exit) parse.peg.free(overlayLoaded);
	assert(overlayLoaded.ok, "DOIR @fixit overlay loads cleanly");
	assert(overlayLoaded.fixitsLoaded == 2, "overlay loaded two DOIR @fixit blocks");
	auto doirFixCompiled = parse.grammar.compileGrammar(doirFixGrammar);
	scope(exit) parse.grammar.free(doirFixCompiled);
	assert(doirFixCompiled.ok, "doir.peg + @fixit overlay compiles");
	auto doirFixTable = parse.fixit.compileFixits(doirFixCompiled, doirFixGrammar.fixits);
	scope(exit) parse.fixit.free(doirFixTable);
	assert(doirFixTable.ok, "DOIR declarative @fixit blocks compile cleanly");
	auto doirFixReport = parse.fixit.verifyFixits(doirFixCompiled, doirFixGrammar.fixits, doirFixTable);
	scope(exit) parse.fixit.free(doirFixReport);
	assert(doirFixReport.ok, "DOIR declarative @fixit blocks pass build-time self-verification");
}

@system unittest {
	// Partial-tree error recovery on a committed multi-declaration grammar preserves valid surrounding declarations and partial children of the broken declaration.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string committedPeg =
		"prog <- decl* !.\n" ~
		"@top\n" ~
		"decl <- 'export'? ' '* ident ' '* ':' ^missing_body ' '* type ' '* '=' ' '* val ';'~missing_body(';') '\\n'?\n" ~
		"@token\nident <- [a-zA-Z_][a-zA-Z0-9_]*\n" ~
		"@token\ntype <- [a-zA-Z0-9_]+\n" ~
		"@token\nval <- [0-9]+\n";
	auto loaded = parse.peg.parsePegInto(grammar, committedPeg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "committed grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "committed grammar compiles");

	static immutable string brokenMulti = "first : i32 = 1;\nsecond : i32 = 2\nthird : i32 = 3;\n";
	auto parsed = parse.vm.parseDocument(compiled, brokenMulti);
	scope(exit) parse.vm.free(parsed);
	assert(!parsed.ok, "missing semicolon on middle declaration reports error");
	assert(parsed.errorCount == 1, "exactly one error reported without cascading into third declaration");
	assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "recovered CST satisfies ECRS invariants");
	auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
	assert(!printed.isNull, "recovered CST prints");
	scope(exit) fp.string.free(printed.get);
	assert(fp.string.equal(printed.get, brokenMulti), "recovered CST preserves every byte verbatim");
	const kids = parse.cst.childrenOf(parsed.tree.store, parsed.tree.root);
	assert(kids.length == 3, "all three declaration CST nodes survive recovery");
}

@system unittest {
	// Seeded random stress test: arbitrary malformed inputs always terminate within bounds, produce valid lossless ECRS CSTs, and survive allocation refusals without leaks.
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string peg =
		"prog <- stmt* !.\n" ~
		"stmt <- 'fn' ^bad_fn ' '* ident '(' ')' '{' stmt* '}' / ident '=' num ';'\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@token\nnum <- [0-9]+\n";
	auto loaded = parse.peg.parsePegInto(grammar, peg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "stress grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "stress grammar compiles");

	static immutable string alphabet = "fn(){}=;012ab \n";
	auto random = fp.algorithms.createRandom(20_261_214);
	char[48] buffer;
	foreach (trial; 0 .. 40) {
		immutable length = 1 + fp.algorithms.randomBelow(random, buffer.length);
		foreach (i; 0 .. length)
			buffer[i] = alphabet[fp.algorithms.randomBelow(random, alphabet.length)];
		const input = buffer[0 .. length];
		auto parsed = parse.vm.parseDocument(compiled, input);
		scope(exit) parse.vm.free(parsed);
		assert(!parsed.allocationFailed, "unbounded parse allocates cleanly");
		assert(parse.cst.validateInvariants(parsed.tree.store, parsed.tree.root), "random input yields valid ECRS CST");
		auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
		assert(!printed.isNull, "random CST prints");
		scope(exit) fp.string.free(printed.get);
		assert(fp.string.equal(printed.get, input), "random CST is 100% lossless");
	}

	// Verify allocation refusal cleans up without leaking or asserting.
	for (size_t budget = 0; budget < 60; ++budget) {
		immutable previous = fp.testing.limitAllocations(budget);
		auto parsed = parse.vm.parseDocument(compiled, "fn a(){x=1;}");
		fp.testing.restoreAllocator(previous);
		immutable ok = parsed.ok;
		parse.vm.free(parsed);
		if (ok) break;
	}
}
