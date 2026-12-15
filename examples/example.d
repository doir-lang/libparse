/// Runnable example demonstrating `libparse`: loading a PEG grammar, self-verifying fix-its, recovering from syntax errors, and rendering Ariadne diagnostics with `libdiagnose`.
module example;

static import diagnose.render;
static import fp.io;
static import fp.string;
static import parse.cst;
static import parse.editor;
static import parse.fixit;
static import parse.grammar;
static import parse.peg;
static import parse.vm;

@nogc nothrow:

/// Runs the demonstration and returns 0 when the example finishes cleanly.
///
/// Returns: Zero on success, or 1 if an error occurred.
extern(C) int main() @trusted {
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	static immutable string miniPeg = "prog <- stmt* !.\nstmt <- ident ' '* ':' ' '* ident ' '* '=' ' '* num ';'? '\\n'?\n@token\nident <- [a-zA-Z_][a-zA-Z0-9_]*\n@token\nnum <- [0-9]+\n";
	auto loaded = parse.peg.parsePegInto(grammar, miniPeg);
	scope(exit) parse.peg.free(loaded);
	if (!loaded.ok) return 1;

	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	if (!compiled.ok) return 1;

	parse.fixit.FixitSet set;
	scope(exit) parse.fixit.free(set);
	immutable exampleIndex = parse.fixit.addExample(set, "D001", "declarations require `: Type` (use `: _` to infer)", "Insert `: _`", "$name:ident = $value:num", "$name : _ = $value");
	if (!parse.fixit.addSampleBinding(set, exampleIndex, "name", "count")) return 1;
	if (!parse.fixit.addSampleBinding(set, exampleIndex, "value", "1")) return 1;

	auto table = parse.fixit.compileFixits(compiled, set);
	scope(exit) parse.fixit.free(table);
	auto report = parse.fixit.verifyFixits(compiled, set, table);
	scope(exit) parse.fixit.free(report);
	if (!report.ok) return 1;

	auto parsed = parse.fixit.parseWithFixits(compiled, table, "count = 42");
	scope(exit) parse.vm.free(parsed);
	auto rendered = parse.editor.renderDiagnostics("demo.doir", parsed.tree.store, parsed.tree.root, diagnose.render.RenderConfig(4, diagnose.render.ColorMode.plain, diagnose.render.CharSet.ascii));
	if (rendered.isNull) return 1;
	scope(exit) fp.string.free(rendered.get);
	cast(void) fp.io.writeAll(fp.io.Console.output, fp.string.slice(rendered.get));
	return 0;
}
