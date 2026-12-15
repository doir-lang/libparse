/// Release-mode performance benchmark suite for `libparse` (`dub run --config=benchmark --build=release --compiler=ldc2`).
/// Measures grammar compilation, full-document parse throughput across DOIR, DOIR+, `@pratt`, and self-hosted `.peg`, Tier-2 fix-it overhead, incremental block reparsing scaling, and ECRS post-parse pass latencies.
module benchmark;

static import bc.thread;
static import ecrs.context;
static import fp.dynarray;
static import fp.io;
static import fp.string;
static import parse.action;
static import parse.codegen;
static import parse.cst;
static import parse.editor;
static import parse.fixit;
static import parse.grammar;
static import parse.peg;
static import parse.vm;

@nogc nothrow:


// --- formatting helpers (zero libc) ------------------------------------------

private void appendUnsigned(ref fp.string.String target, ulong value) @trusted {
	char[24] digits;
	size_t count = 0;
	ulong current = value;
	if (current == 0) {
		cast(void) fp.string.append(target, '0');
		return;
	}
	while (current > 0) {
		digits[count++] = cast(char)('0' + (current % 10));
		current /= 10;
	}
	foreach_reverse (i; 0 .. count)
		cast(void) fp.string.append(target, digits[i]);
}

private void appendFixed2(ref fp.string.String target, double value) @trusted {
	immutable scaled = cast(ulong)(value * 100.0 + 0.5);
	appendUnsigned(target, scaled / 100);
	cast(void) fp.string.append(target, '.');
	immutable frac = scaled % 100;
	if (frac < 10) cast(void) fp.string.append(target, '0');
	appendUnsigned(target, frac);
}

private void writeLine(const(char)[] text) @trusted {
	cast(void) fp.io.writeAll(fp.io.Console.output, text);
	cast(void) fp.io.writeAll(fp.io.Console.output, "\n");
}

private void reportThroughput(const(char)[] label, size_t bytes, size_t iterations, ulong elapsedNs, size_t nodeCount) @trusted {
	immutable double avgUs = (cast(double) elapsedNs / cast(double) iterations) / 1_000.0;
	immutable double totalSec = cast(double) elapsedNs / 1_000_000_000.0;
	immutable double mbPerSec = totalSec > 0.0 ? (cast(double)(bytes * iterations) / (1024.0 * 1024.0)) / totalSec : 0.0;
	fp.string.String line;
	scope(exit) fp.string.free(line);
	cast(void) fp.string.append(line, "THROUGHPUT|");
	cast(void) fp.string.append(line, label);
	cast(void) fp.string.append(line, "|bytes=");
	appendUnsigned(line, bytes);
	cast(void) fp.string.append(line, "|iters=");
	appendUnsigned(line, iterations);
	cast(void) fp.string.append(line, "|avg_us=");
	appendFixed2(line, avgUs);
	cast(void) fp.string.append(line, "|mb_s=");
	appendFixed2(line, mbPerSec);
	cast(void) fp.string.append(line, "|nodes=");
	appendUnsigned(line, nodeCount);
	if (nodeCount > 0 && iterations > 0) {
		immutable double nsPerEntity = (cast(double) elapsedNs / cast(double) iterations) / cast(double) nodeCount;
		cast(void) fp.string.append(line, "|ns_entity=");
		appendFixed2(line, nsPerEntity);
	}
	writeLine(fp.string.slice(line));
}

private void reportLatency(const(char)[] category, const(char)[] label, size_t items, size_t iterations, ulong elapsedNs) @trusted {
	immutable double avgUs = (cast(double) elapsedNs / cast(double) iterations) / 1_000.0;
	fp.string.String line;
	scope(exit) fp.string.free(line);
	cast(void) fp.string.append(line, category);
	cast(void) fp.string.append(line, "|");
	cast(void) fp.string.append(line, label);
	cast(void) fp.string.append(line, "|items=");
	appendUnsigned(line, items);
	cast(void) fp.string.append(line, "|iters=");
	appendUnsigned(line, iterations);
	cast(void) fp.string.append(line, "|avg_us=");
	appendFixed2(line, avgUs);
	writeLine(fp.string.slice(line));
}


// --- workload builders -------------------------------------------------------

private fp.string.String buildDoirSource(size_t blockCount) @trusted {
	fp.string.String output;
	foreach (i; 0 .. blockCount) {
		cast(void) fp.string.append(output, "/* block comment */\nfunc_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " : (input: std.u64) -> std.u64 = {\n\tlocal_a : std.u64 = 1\n\tlocal_b : std.u64 = 42\n\tresult : std.u64 = input\n}\n");
	}
	return output;
}

private fp.string.String buildUnicodeDoirSource(size_t blockCount) @trusted {
	fp.string.String output;
	foreach (i; 0 .. blockCount) {
		cast(void) fp.string.append(output, "/* 日本語コメント */\n関数_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " : (入力_αβ: std.u64) -> std.u64 = {\n\t変数_éà : std.u64 = 1\n\t計算_λμ : std.u64 = 42\n\t結果_Ω : std.u64 = 入力_αβ\n}\n");
	}
	return output;
}

private fp.string.String buildDoirUnicodePeg(const(char)[] rawDoirPeg) @trusted {
	immutable cut = fp.string.find(rawDoirPeg, "UnicodeIdentifierContinue <-", 0);
	fp.string.String output;
	cast(void) fp.string.append(output, rawDoirPeg[0 .. cut]);
	cast(void) fp.string.append(output, "UnicodeIdentifierContinue <- \\p{XID_Continue}\nUnicodeIdentifierStart <- [\\p{XID_Start}_]\n");
	return output;
}

private fp.string.String buildDoirPlusSource(size_t blockCount) @trusted {
	fp.string.String output;
	foreach (i; 0 .. blockCount) {
		cast(void) fp.string.append(output, "fn_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " := (x: std.u64) -> std.u64 = {\n\ta := x `add` 1 |> double(2)\n\tb : std.u64 = a\n\tb\n}\n");
	}
	return output;
}

private fp.string.String buildPrattSource(size_t lineCount) @trusted {
	fp.string.String output;
	foreach (i; 0 .. lineCount) {
		cast(void) fp.string.append(output, "2 + 3 * 4 ^ 2 - (1 + 5) * 7 + -8 + 10 / 2;\n");
	}
	return output;
}

private fp.string.String buildPegSource(size_t repeatCount) @trusted {
	fp.string.String output;
	foreach (i; 0 .. repeatCount) {
		cast(void) fp.string.append(output, "# rule group\n@top\nrule_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " <- 'let' ^missing_name ident_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " '=' [0-9]+ ';'\n@token\n@semantic(identifier)\nident_");
		appendUnsigned(output, i);
		cast(void) fp.string.append(output, " <- [a-zA-Z_][a-zA-Z0-9_]*\n");
	}
	return output;
}

private parse.action.ActionStatus countActionNode(ref ecrs.context.Context store, ref const parse.action.ActionContext context) @nogc nothrow {
	cast(void) store;
	auto counter = cast(size_t*) context.userData;
	(*counter)++;
	return parse.action.ActionStatus.ok;
}


// --- benchmark groups --------------------------------------------------------

private void benchCompileAndCodegen() @trusted {
	static immutable string pegGrammar = import("peg.peg");
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");
	static immutable string prattPeg =
		"prog <- ws (expr ws ';' ws)* !.\n" ~
		"@pratt\nexpr <- primary\n" ~
		"  -- power:\n  | right pow <- '^'\n" ~
		"  -- unary:\n  | prefix neg <- '-'\n" ~
		"  -- multiplicative:\n  | left mul <- '*'\n  | left div <- '/'\n" ~
		"  -- additive:\n  | left add <- '+'\n  | left sub <- '-'\n" ~
		"primary <- '(' ws expr ws ')' / num\n" ~
		"@token\nnum <- [0-9]+\n@trivia\nws <- [ \\t\\r\\n]*\n";

	// 1. peg.peg compile
	{
		enum size_t iters = 20;
		size_t rules = 0;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, pegGrammar);
			scope(exit) parse.peg.free(loaded);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			rules = fp.dynarray.size(compiled.rules);
		}
		reportLatency("COMPILE", "peg.peg (self-hosted)", rules, iters, bc.thread.monotonicNanoseconds() - start);
	}

	// 2. doir.peg compile
	{
		enum size_t iters = 20;
		size_t rules = 0;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
			scope(exit) parse.peg.free(loaded);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			rules = fp.dynarray.size(compiled.rules);
		}
		reportLatency("COMPILE", "doir.peg", rules, iters, bc.thread.monotonicNanoseconds() - start);
	}

	// 2b. doir.peg with built-in \p{XID_Start} / \p{XID_Continue} compile
	{
		auto unicodePeg = buildDoirUnicodePeg(doirPeg);
		scope(exit) fp.string.free(unicodePeg);
		const pegSlice = fp.string.slice(unicodePeg);
		enum size_t iters = 20;
		size_t rules = 0;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, pegSlice);
			scope(exit) parse.peg.free(loaded);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			rules = fp.dynarray.size(compiled.rules);
		}
		reportLatency("COMPILE", "doir.peg (\\p{XID_*})", rules, iters, bc.thread.monotonicNanoseconds() - start);
	}

	// 3. doir.peg + doir_plus.peg compile + codegen
	{
		enum size_t iters = 20;
		size_t rules = 0;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto baseLoaded = parse.peg.parsePegInto(grammar, doirPeg);
			scope(exit) parse.peg.free(baseLoaded);
			auto plusLoaded = parse.peg.parsePegInto(grammar, doirPlusPeg);
			scope(exit) parse.peg.free(plusLoaded);
			parse.grammar.setStartRule(grammar, parse.grammar.findRule(grammar, "plus_program"));
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			rules = fp.dynarray.size(compiled.rules);
		}
		reportLatency("COMPILE", "doir.peg + doir_plus.peg", rules, iters, bc.thread.monotonicNanoseconds() - start);

		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto baseLoaded = parse.peg.parsePegInto(grammar, doirPeg);
		scope(exit) parse.peg.free(baseLoaded);
		auto plusLoaded = parse.peg.parsePegInto(grammar, doirPlusPeg);
		scope(exit) parse.peg.free(plusLoaded);
		enum size_t cgIters = 100;
		size_t generatedBytes = 0;
		immutable cgStart = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. cgIters) {
			auto generated = parse.codegen.generateDBindings(grammar, parse.codegen.CodegenOptions("doir_plus.cst"));
			if (!generated.isNull) {
				generatedBytes = fp.string.size(generated.get);
				fp.string.free(generated.get);
			}
		}
		reportLatency("CODEGEN", "doir_plus typed D bindings", generatedBytes, cgIters, bc.thread.monotonicNanoseconds() - cgStart);
	}

	// 4. @pratt grammar compile
	{
		enum size_t iters = 50;
		size_t rules = 0;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, prattPeg);
			scope(exit) parse.peg.free(loaded);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			rules = fp.dynarray.size(compiled.rules);
		}
		reportLatency("COMPILE", "@pratt expression grammar", rules, iters, bc.thread.monotonicNanoseconds() - start);
	}
}

private void benchThroughput() @trusted {
	static immutable string doirPeg = import("doir.peg");
	static immutable string doirPlusPeg = import("doir_plus.peg");
	static immutable string pegGrammar = import("peg.peg");
	static immutable string prattPeg =
		"prog <- ws (expr ws ';' ws)* !.\n" ~
		"@pratt\nexpr <- primary\n" ~
		"  -- power:\n  | right pow <- '^'\n" ~
		"  -- unary:\n  | prefix neg <- '-'\n" ~
		"  -- multiplicative:\n  | left mul <- '*'\n  | left div <- '/'\n" ~
		"  -- additive:\n  | left add <- '+'\n  | left sub <- '-'\n" ~
		"primary <- '(' ws expr ws ')' / num\n" ~
		"@token\nnum <- [0-9]+\n@trivia\nws <- [ \\t\\r\\n]*\n";

	// DOIR throughput at 4 KB, 32 KB, 128 KB
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
		scope(exit) parse.peg.free(loaded);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		static immutable size_t[3] blockCounts = [30, 240, 960];
		static immutable size_t[3] iterCounts = [40, 10, 4];
		static immutable string[3] labels = ["DOIR (~4 KB)", "DOIR (~32 KB)", "DOIR (~128 KB)"];
		foreach (k; 0 .. 3) {
			auto source = buildDoirSource(blockCounts[k]);
			scope(exit) fp.string.free(source);
			const slice = fp.string.slice(source);
			// Warmup
			auto warm = parse.vm.parseDocument(compiled, slice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iterCounts[k]) {
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], slice.length, iterCounts[k], bc.thread.monotonicNanoseconds() - start, nodes);
		}
	}

	// DOIR annotated (`@token` + `@trivia`) throughput at 4 KB, 32 KB, 128 KB
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
		scope(exit) parse.peg.free(loaded);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.RuleRole.token);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.RuleRole.token);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "_"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "wsc"), parse.grammar.RuleRole.trivia);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		static immutable size_t[3] blockCounts = [30, 240, 960];
		static immutable size_t[3] iterCounts = [50, 15, 5];
		static immutable string[3] labels = ["DOIR annotated (~4 KB)", "DOIR annotated (~32 KB)", "DOIR annotated (~128 KB)"];
		foreach (k; 0 .. 3) {
			auto source = buildDoirSource(blockCounts[k]);
			scope(exit) fp.string.free(source);
			const slice = fp.string.slice(source);
			auto warm = parse.vm.parseDocument(compiled, slice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iterCounts[k]) {
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], slice.length, iterCounts[k], bc.thread.monotonicNanoseconds() - start, nodes);
		}
	}

	// DOIR annotated (`@token` + `@trivia` + `@inline` factoring helpers) throughput at 32 KB and 128 KB
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
		scope(exit) parse.peg.free(loaded);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.RuleRole.token);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.RuleRole.token);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "_"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "wsc"), parse.grammar.RuleRole.trivia);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "assignment_value"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Type"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Terminator"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "deducible_type"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "block_start"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "UnicodeIdentifierStart"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "UnicodeIdentifierContinue"), parse.grammar.RuleRole.inlined);
		parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "HexDigit"), parse.grammar.RuleRole.inlined);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		static immutable size_t[2] blockCounts = [240, 960];
		static immutable size_t[2] iterCounts = [40, 20];
		static immutable string[2] labels = ["DOIR annotated + @inline (~32 KB)", "DOIR annotated + @inline (~128 KB)"];
		static immutable string[2] parseOnlyLabels = ["DOIR parse-only (no free, ~32 KB)", "DOIR parse-only (no free, ~128 KB)"];
		foreach (k; 0 .. 2) {
			auto source = buildDoirSource(blockCounts[k]);
			scope(exit) fp.string.free(source);
			const slice = fp.string.slice(source);
			auto warm = parse.vm.parseDocument(compiled, slice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iterCounts[k]) {
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], slice.length, iterCounts[k], bc.thread.monotonicNanoseconds() - start, nodes);

			ulong parseOnlyNs = 0;
			foreach (i; 0 .. iterCounts[k]) {
				immutable iterStart = bc.thread.monotonicNanoseconds();
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parseOnlyNs += bc.thread.monotonicNanoseconds() - iterStart;
				parse.vm.free(parsed);
			}
			reportThroughput(parseOnlyLabels[k], slice.length, iterCounts[k], parseOnlyNs, nodes);
		}
	}

	// DOIR+ throughput at ~4 KB, ~32 KB, ~128 KB
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto baseLoaded = parse.peg.parsePegInto(grammar, doirPeg);
		scope(exit) parse.peg.free(baseLoaded);
		auto plusLoaded = parse.peg.parsePegInto(grammar, doirPlusPeg);
		scope(exit) parse.peg.free(plusLoaded);
		parse.grammar.setStartRule(grammar, parse.grammar.findRule(grammar, "plus_program"));
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		static immutable size_t[3] blockCounts = [40, 320, 1280];
		static immutable size_t[3] iterCounts = [40, 10, 4];
		static immutable string[3] labels = ["DOIR+ (~4 KB)", "DOIR+ (~32 KB)", "DOIR+ (~128 KB)"];
		foreach (k; 0 .. 3) {
			auto source = buildDoirPlusSource(blockCounts[k]);
			scope(exit) fp.string.free(source);
			const slice = fp.string.slice(source);
			auto warm = parse.vm.parseDocument(compiled, slice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iterCounts[k]) {
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], slice.length, iterCounts[k], bc.thread.monotonicNanoseconds() - start, nodes);
		}
	}

	// @pratt expression throughput at ~4 KB, ~32 KB, ~128 KB
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, prattPeg);
		scope(exit) parse.peg.free(loaded);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		static immutable size_t[3] lineCounts = [100, 800, 3200];
		static immutable size_t[3] iterCounts = [50, 10, 4];
		static immutable string[3] labels = ["@pratt (~4 KB)", "@pratt (~32 KB)", "@pratt (~128 KB)"];
		foreach (k; 0 .. 3) {
			auto source = buildPrattSource(lineCounts[k]);
			scope(exit) fp.string.free(source);
			const slice = fp.string.slice(source);
			auto warm = parse.vm.parseDocument(compiled, slice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iterCounts[k]) {
				auto parsed = parse.vm.parseDocument(compiled, slice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], slice.length, iterCounts[k], bc.thread.monotonicNanoseconds() - start, nodes);
		}
	}

	// Self-hosted peg.peg parsing a ~32 KB .peg file
	{
		parse.grammar.Grammar grammar;
		scope(exit) parse.grammar.free(grammar);
		auto loaded = parse.peg.parsePegInto(grammar, pegGrammar);
		scope(exit) parse.peg.free(loaded);
		auto compiled = parse.grammar.compileGrammar(grammar);
		scope(exit) parse.grammar.free(compiled);

		auto source = buildPegSource(220);
		scope(exit) fp.string.free(source);
		const slice = fp.string.slice(source);
		auto warm = parse.vm.parseDocument(compiled, slice);
		immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
		parse.vm.free(warm);

		enum size_t iters = 10;
		immutable start = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. iters) {
			auto parsed = parse.vm.parseDocument(compiled, slice);
			parse.vm.free(parsed);
		}
		reportThroughput("Self-hosted PEG (~32 KB)", slice.length, iters, bc.thread.monotonicNanoseconds() - start, nodes);
	}

	// Non-ASCII UTF-8 DOIR throughput: explicit 700 ranges vs built-in O(1) \p{XID_*}
	{
		auto utfSource = buildUnicodeDoirSource(200);
		scope(exit) fp.string.free(utfSource);
		const utfSlice = fp.string.slice(utfSource);
		auto unicodePeg = buildDoirUnicodePeg(doirPeg);
		scope(exit) fp.string.free(unicodePeg);

		static immutable string[2] labels = ["DOIR UTF-8 (700 ranges)", "DOIR UTF-8 (\\p{XID_*})"];
		const(char)[][2] grammarTexts = [doirPeg, fp.string.slice(unicodePeg)];
		foreach (k; 0 .. 2) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, grammarTexts[k]);
			scope(exit) parse.peg.free(loaded);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.RuleRole.token);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.RuleRole.token);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.RuleRole.trivia);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.RuleRole.trivia);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "_"), parse.grammar.RuleRole.trivia);
			parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "wsc"), parse.grammar.RuleRole.trivia);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);

			auto warm = parse.vm.parseDocument(compiled, utfSlice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			enum size_t iters = 15;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto parsed = parse.vm.parseDocument(compiled, utfSlice);
				parse.vm.free(parsed);
			}
			reportThroughput(labels[k], utfSlice.length, iters, bc.thread.monotonicNanoseconds() - start, nodes);
		}

		// Pure non-ASCII identifier scan (1 token, isolates O(1) bit-trie vs 700-range binary search).
		fp.string.String denseUtf;
		scope(exit) fp.string.free(denseUtf);
		foreach (i; 0 .. 4000)
			cast(void) fp.string.append(denseUtf, "αβγδλμΩ日本語変数café");
		const denseSlice = fp.string.slice(denseUtf);

		immutable cut = fp.string.find(doirPeg, "UnicodeIdentifierContinue <-", 0);
		const rangeRule = doirPeg[cut .. $];
		fp.string.String rangeScanPeg;
		scope(exit) fp.string.free(rangeScanPeg);
		cast(void) fp.string.append(rangeScanPeg, "@token\nprog <- UnicodeIdentifierContinue+ !.\n", rangeRule);

		static immutable string[2] scanLabels = ["UTF-8 scan (700 ranges)", "UTF-8 scan (\\p{XID_Continue})"];
		const(char)[][2] scanGrammars = [fp.string.slice(rangeScanPeg), "@token\nprog <- \\p{XID_Continue}+ !.\n"];
		foreach (k; 0 .. 2) {
			parse.grammar.Grammar grammar;
			scope(exit) parse.grammar.free(grammar);
			auto loaded = parse.peg.parsePegInto(grammar, scanGrammars[k]);
			scope(exit) parse.peg.free(loaded);
			auto compiled = parse.grammar.compileGrammar(grammar);
			scope(exit) parse.grammar.free(compiled);
			auto warm = parse.vm.parseDocument(compiled, denseSlice);
			immutable nodes = parse.cst.nodeCount(warm.tree.store, warm.tree.root);
			parse.vm.free(warm);

			enum size_t scanIters = 100;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. scanIters) {
				auto parsed = parse.vm.parseDocument(compiled, denseSlice);
				parse.vm.free(parsed);
			}
			reportThroughput(scanLabels[k], denseSlice.length, scanIters, bc.thread.monotonicNanoseconds() - start, nodes);
		}
	}
}

private void benchIncrementalAndPipeline() @trusted {
	static immutable string doirPeg = import("doir.peg");
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
	scope(exit) parse.peg.free(loaded);
	parse.grammar.setRuleTopLevel(grammar, parse.grammar.findRule(grammar, "assignment"), parse.grammar.TopLevelPolicy.topLevelItem);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "assignment"), parse.grammar.RuleRole.symbol);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.RuleRole.token);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.RuleRole.token);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "_"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "wsc"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleDelimiter(grammar, parse.grammar.findRule(grammar, "Block"), parse.grammar.DelimiterKind.braces);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.SemanticKind.identifier);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.SemanticKind.number);
	parse.grammar.setRuleSemantic(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.SemanticKind.comment);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);

	// Incremental reparsing scaling across 10, 50, 200, 500, 1000 blocks.
	static immutable size_t[5] blockSizes = [10, 50, 200, 500, 1000];
	foreach (blockCount; blockSizes) {
		auto source = buildDoirSource(blockCount);
		scope(exit) fp.string.free(source);
		const slice = fp.string.slice(source);

		// Measure full reparse.
		immutable fullIters = blockCount <= 50 ? 30 : (blockCount <= 200 ? 10 : 4);
		immutable fullStart = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. fullIters) {
			auto fullParsed = parse.vm.parseDocument(compiled, slice);
			parse.vm.free(fullParsed);
		}
		immutable fullNs = bc.thread.monotonicNanoseconds() - fullStart;

		// Measure incremental edit inside middle block (`= 1` <-> `= 99`).
		auto tree = parse.vm.parseDocument(compiled, slice);
		scope(exit) parse.vm.free(tree);
		immutable midMarker = fp.string.find(slice, "local_a : std.u64 = 1", slice.length / 2);
		immutable editPos = midMarker + 20;
		enum size_t incIters = 100;
		size_t lastReused = 0;
		size_t lastReparsed = 0;
		immutable incStart = bc.thread.monotonicNanoseconds();
		foreach (i; 0 .. incIters) {
			parse.vm.IncrementalStats stats;
			if ((i & 1) == 0) {
				cast(void) parse.vm.parseIncremental(compiled, tree.tree.store, tree.tree.root, parse.cst.SourceEdit(editPos, editPos + 1, "99"), stats);
			} else {
				cast(void) parse.vm.parseIncremental(compiled, tree.tree.store, tree.tree.root, parse.cst.SourceEdit(editPos, editPos + 2, "1"), stats);
			}
			lastReused = stats.reusedNodes;
			lastReparsed = stats.reparsedNodes;
		}
		immutable incNs = bc.thread.monotonicNanoseconds() - incStart;

		immutable double fullUs = (cast(double) fullNs / cast(double) fullIters) / 1_000.0;
		immutable double incUs = (cast(double) incNs / cast(double) incIters) / 1_000.0;
		immutable double speedup = incUs > 0.0 ? fullUs / incUs : 0.0;

		fp.string.String line;
		scope(exit) fp.string.free(line);
		cast(void) fp.string.append(line, "INCREMENTAL|blocks=");
		appendUnsigned(line, blockCount);
		cast(void) fp.string.append(line, "|bytes=");
		appendUnsigned(line, slice.length);
		cast(void) fp.string.append(line, "|full_us=");
		appendFixed2(line, fullUs);
		cast(void) fp.string.append(line, "|inc_us=");
		appendFixed2(line, incUs);
		cast(void) fp.string.append(line, "|speedup=");
		appendFixed2(line, speedup);
		cast(void) fp.string.append(line, "|reused=");
		appendUnsigned(line, lastReused);
		cast(void) fp.string.append(line, "|reparsed=");
		appendUnsigned(line, lastReparsed);
		writeLine(fp.string.slice(line));
	}

	// Post-parse ECRS pipeline breakdown on a ~32 KB DOIR document (240 blocks).
	{
		auto source = buildDoirSource(240);
		scope(exit) fp.string.free(source);
		const slice = fp.string.slice(source);
		auto parsed = parse.vm.parseDocument(compiled, slice);
		scope(exit) parse.vm.free(parsed);
		immutable nodes = parse.cst.nodeCount(parsed.tree.store, parsed.tree.root);

		// Tier-2 fix-it table valid-code overhead check.
		parse.fixit.FixitSet set;
		scope(exit) parse.fixit.free(set);
		immutable ex1 = parse.fixit.addExample(set, "D001", "DOIR declarations require `: Type`", "Insert `: _`", "$name:Identifier = $value:Constant", "$name : _ = $value");
		cast(void) parse.fixit.addSampleBinding(set, ex1, "name", "x");
		cast(void) parse.fixit.addSampleBinding(set, ex1, "value", "1");
		auto fixitTable = parse.fixit.compileFixits(compiled, set);
		scope(exit) parse.fixit.free(fixitTable);
		{
			enum size_t iters = 10;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto run = parse.fixit.parseWithFixits(compiled, fixitTable, slice);
				parse.vm.free(run);
			}
			reportThroughput("DOIR (~32 KB) + Tier-2 FixitTable", slice.length, iters, bc.thread.monotonicNanoseconds() - start, nodes);
		}

		// printLossless
		{
			enum size_t iters = 50;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto printed = parse.cst.printLossless(parsed.tree.store, parsed.tree.root);
				if (!printed.isNull) fp.string.free(printed.get);
			}
			reportLatency("PIPELINE", "printLossless (~32 KB)", nodes, iters, bc.thread.monotonicNanoseconds() - start);
		}

		// parse.action bottom-up traversal
		{
			size_t hits = 0;
			parse.action.ActionRegistry registry;
			scope(exit) parse.action.free(registry);
			cast(void) parse.action.registerRuleAction(registry, "assignment", &countActionNode, &hits);
			cast(void) parse.action.registerRuleAction(registry, "Block", &countActionNode, &hits);
			cast(void) parse.action.registerRuleAction(registry, "FunctionType", &countActionNode, &hits);
			cast(void) parse.action.registerRuleAction(registry, "parameter", &countActionNode, &hits);
			auto bound = parse.action.bindActions(registry, compiled);
			scope(exit) parse.action.free(bound);
			enum size_t iters = 30;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				cast(void) parse.action.runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root);
			}
			reportLatency("PIPELINE", "parse.action bottom-up (~32 KB)", hits / iters, iters, bc.thread.monotonicNanoseconds() - start);
		}

		// parse.editor queries
		{
			enum size_t iters = 20;
			size_t tokenCount = 0;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto tokens = parse.editor.collectSemanticTokens(compiled, parsed.tree.store, parsed.tree.root);
				tokenCount = fp.dynarray.size(tokens);
				fp.dynarray.free(tokens);
			}
			reportLatency("PIPELINE", "editor.collectSemanticTokens (~32 KB)", tokenCount, iters, bc.thread.monotonicNanoseconds() - start);
		}
		{
			enum size_t iters = 30;
			size_t foldCount = 0;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto folds = parse.editor.collectFoldingRanges(compiled, parsed.tree.store, parsed.tree.root);
				foldCount = fp.dynarray.size(folds);
				fp.dynarray.free(folds);
			}
			reportLatency("PIPELINE", "editor.collectFoldingRanges (~32 KB)", foldCount, iters, bc.thread.monotonicNanoseconds() - start);
		}
		{
			enum size_t iters = 30;
			size_t symCount = 0;
			immutable start = bc.thread.monotonicNanoseconds();
			foreach (i; 0 .. iters) {
				auto symbols = parse.editor.collectDocumentSymbols(compiled, parsed.tree.store, parsed.tree.root);
				symCount = fp.dynarray.size(symbols);
				fp.dynarray.free(symbols);
			}
			reportLatency("PIPELINE", "editor.collectDocumentSymbols (~32 KB)", symCount, iters, bc.thread.monotonicNanoseconds() - start);
		}
	}
}

private void profileDoirLoop() @trusted {
	static immutable string doirPeg = import("doir.peg");
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, doirPeg);
	scope(exit) parse.peg.free(loaded);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Identifier"), parse.grammar.RuleRole.token);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Constant"), parse.grammar.RuleRole.token);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LongComment"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "LineComment"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "_"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "wsc"), parse.grammar.RuleRole.trivia);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "assignment_value"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Type"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "Terminator"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "deducible_type"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "block_start"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "UnicodeIdentifierStart"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "UnicodeIdentifierContinue"), parse.grammar.RuleRole.inlined);
	parse.grammar.setRuleRole(grammar, parse.grammar.findRule(grammar, "HexDigit"), parse.grammar.RuleRole.inlined);
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);

	auto source = buildDoirSource(960);
	scope(exit) fp.string.free(source);
	const slice = fp.string.slice(source);
	size_t nodes = 0;
	size_t tokens = 0;
	size_t steps = 0;
	ulong parseOnlyNs = 0;
	enum size_t iters = 200;
	foreach (i; 0 .. iters) {
		immutable start = bc.thread.monotonicNanoseconds();
		auto parsed = parse.vm.parseDocument(compiled, slice);
		parseOnlyNs += bc.thread.monotonicNanoseconds() - start;
		if (i == 0) {
			nodes = parse.cst.nodeCount(parsed.tree.store, parsed.tree.root);
			tokens = parse.cst.documentTokensOf(parsed.tree.store, parsed.tree.root).length;
			steps = parsed.stepsExecuted;
		}
		parse.vm.free(parsed);
	}
	reportThroughput("PROFILE DOIR parse-only (~128 KB)", slice.length, iters, parseOnlyNs, nodes);
	fp.string.String meta;
	scope(exit) fp.string.free(meta);
	cast(void) fp.string.append(meta, "PROFILE_META|steps=");
	appendUnsigned(meta, steps);
	cast(void) fp.string.append(meta, "|tokens=");
	appendUnsigned(meta, tokens);
	cast(void) fp.string.append(meta, "|nodes=");
	appendUnsigned(meta, nodes);
	cast(void) fp.string.append(meta, "|ns_step=");
	appendFixed2(meta, (cast(double) parseOnlyNs / cast(double) iters) / cast(double) steps);
	writeLine(fp.string.slice(meta));
}

/// Runs all `libparse` performance benchmarks and prints structured results.
///
/// Params:
///   argumentCount = Number of command-line arguments.
///   argumentValues = NUL-terminated argument strings.
///
/// Returns: Zero on success.
extern(C) int main(int argumentCount, const(char)** argumentValues) @trusted {
	if (argumentCount > 1 && fp.string.sliceTerminated(argumentValues[1]) == "--profile-doir") {
		profileDoirLoop();
		return 0;
	}
	benchCompileAndCodegen();
	benchThroughput();
	benchIncrementalAndPipeline();
	return 0;
}
