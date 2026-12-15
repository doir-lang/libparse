/// Top-level convenience module re-exporting every `parse.*` submodule.
///
/// Examples:
/// ---
/// static import parse.grammar;
/// static import parse.peg;
/// static import parse.vm;
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "start <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "ok");
/// scope(exit) parse.vm.free(parsed);
/// assert(parsed.ok);
/// ---
module parse;

public import parse.action;
public import parse.capi;
public import parse.codegen;
public import parse.cst;
public import parse.editor;
public import parse.fixit;
public import parse.grammar;
public import parse.peg;
public import parse.vm;
