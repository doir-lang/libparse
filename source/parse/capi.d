/// Thin C99 embedding ABI (`libparse`, matching `include/libparse.h`) exposing grammar loading, fix-it compilation and self-verification, ECRS-backed lossless CST parsing, incremental reparsing, CST navigation, and `libdiagnose` rendering.
module parse.capi;

static import diagnose.render;
static import ecrs.context;
static import ecrs.registry;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import parse.cst;
static import parse.editor;
static import parse.fixit;
static import parse.grammar;
static import parse.peg;
static import parse.vm;
static import std.typecons;

@nogc nothrow:


// --- C99 ABI types and status codes (matching `include/libparse.h`) ----------

/// Status codes returned by C ABI functions (`parse_status_t`).
enum ParseStatus : int {
	PARSE_OK = 0, /// Operation succeeded.
	PARSE_ERR_INVALID_ARG = 1, /// Null or invalid argument.
	PARSE_ERR_GRAMMAR = 2, /// PEG parse error or grammar compilation failure.
	PARSE_ERR_VERIFY = 3, /// One or more fix-it examples failed build-time self-verification.
	PARSE_ERR_NOT_FOUND = 4, /// Requested rule, node, or diagnostic index does not exist.
	PARSE_ERR_OOM = 5, /// Allocation was refused.
}

/// Opaque mutable grammar builder handle (`parse_grammar_t`).
extern(C) struct ParseGrammar {
	parse.grammar.Grammar grammar; /// Mutable grammar IR.
	parse.fixit.FixitSet fixits; /// Registered `bad` -> `good` fix-it examples.
}

/// Opaque compiled grammar and fix-it table handle (`parse_compiled_t`).
extern(C) struct ParseCompiled {
	parse.grammar.CompiledGrammar compiled; /// Compiled bytecode, tables, and lint warnings.
	parse.fixit.FixitSet examples; /// Copied example set retained for verification.
	parse.fixit.FixitTable table; /// Compiled Tier-1 fingerprints and Tier-2 productions.
}

/// Opaque parsed ECRS syntax tree handle (`parse_tree_t`).
extern(C) struct ParseTree {
	parse.vm.ParseResult result; /// Owned ECRS-backed `ParseResult`.
}

/// C-ABI node summary matching `parse_node_info_t`.
extern(C) struct ParseNodeInfo {
	uint entity_id; /// Backing ECRS `EntityId`.
	uint parent_id; /// Parent ECRS `EntityId`, or 0 (`invalidEntity`) for root.
	uint rule_id; /// Grammar `RuleId`, or `UINT32_MAX`.
	uint child_count; /// Number of ordered CST child entities.
	size_t start_byte; /// Inclusive UTF-8 start byte offset.
	size_t end_byte; /// Exclusive UTF-8 end byte offset.
	ushort token_kind; /// Leaf token kind, or `UINT16_MAX`.
	ubyte node_kind; /// `parse.cst.NodeKind` discriminator.
	ubyte flags; /// `parse.cst.NodeFlag` bitmask.
}

/// C-ABI diagnostic summary matching `parse_diagnostic_info_t`.
extern(C) struct ParseDiagnosticInfo {
	size_t start_byte; /// Inclusive primary UTF-8 byte offset.
	size_t end_byte; /// Exclusive primary UTF-8 byte offset.
	const(char)* code; /// Borrowed NUL-terminated diagnostic code (valid while tree lives).
	size_t code_len; /// Byte length of `code`.
	const(char)* message; /// Borrowed NUL-terminated headline message.
	size_t message_len; /// Byte length of `message`.
	const(char)* fix_title; /// Borrowed primary quick-fix title, or null if none.
	size_t fix_title_len; /// Byte length of `fix_title`.
	const(char)* fix_replacement; /// Borrowed primary quick-fix replacement text, or null if none.
	size_t fix_replacement_len; /// Byte length of `fix_replacement`.
	size_t fix_start_byte; /// Primary quick-fix start byte offset.
	size_t fix_end_byte; /// Primary quick-fix end byte offset.
	ubyte severity; /// `parse.cst.DiagnosticSeverity`.
	ubyte has_fix; /// Non-zero if a primary quick-fix edit is populated.
}

/// C-ABI incremental reparse telemetry matching `parse_incremental_stats_t`.
extern(C) struct ParseIncrementalStats {
	size_t reused_nodes; /// Untouched ECRS CST entities preserved in place.
	size_t reparsed_nodes; /// Newly created CST entities.
	size_t reparsed_bytes; /// Bytes re-executed by the VM.
	size_t total_bytes; /// Total byte length of updated document.
	ubyte fell_back_to_full; /// Non-zero if a full reparse was required.
}

/// C-ABI lexical hook callback signature matching `parse_lexical_hook_fn`.
alias ParseLexicalHookFn = extern(C) int function(const(char)* source, size_t source_len, size_t offset, void* user_data, size_t* out_end_offset, ushort* out_token_kind) @nogc nothrow;


// --- grammar lifecycle and configuration -------------------------------------

/// Allocates a new mutable `ParseGrammar` handle; release with `parse_grammar_destroy`.
///
/// Returns: Newly allocated `ParseGrammar*`, or null on allocation refusal.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// assert(handle !is null);
/// parse_grammar_destroy(handle);
/// ---
export extern(C) ParseGrammar* parse_grammar_create() @trusted {
	auto handle = fp.pointer.allocate!ParseGrammar(1);
	if (handle is null) return null;
	*handle = ParseGrammar.init;
	return handle;
}

/// Releases all resources owned by `grammar` and frees the handle.
///
/// Params:
///   grammar = Grammar handle to destroy (null is a no-op).
///
/// Examples:
/// ---
/// parse_grammar_destroy(null);
/// ---
export extern(C) void parse_grammar_destroy(ParseGrammar* grammar) @trusted {
	if (grammar is null) return;
	parse.grammar.free(grammar.grammar);
	parse.fixit.free(grammar.fixits);
	fp.pointer.free(grammar);
}

/// Loads or merges PEG grammar text into `grammar`.
///
/// Params:
///   grammar = Target grammar handle.
///   peg_source = UTF-8 PEG text pointer.
///   peg_len = Byte length of `peg_source` (`0` measures via NUL terminator).
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// assert(parse_grammar_load_peg(handle, "start <- 'ok'\n".ptr, 0) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_grammar_load_peg(ParseGrammar* grammar, const(char)* peg_source, size_t peg_len) @trusted {
	if (grammar is null || peg_source is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const text = sliceInput(peg_source, peg_len);
	auto loaded = parse.peg.parsePegInto(grammar.grammar, text);
	scope(exit) parse.peg.free(loaded);
	return loaded.ok ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_GRAMMAR;
}

/// Sets the start rule of `grammar` by name.
///
/// Params:
///   grammar = Target grammar handle.
///   rule_name = Rule name pointer.
///   rule_name_len = Byte length of `rule_name` (`0` measures via NUL terminator).
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// assert(parse_grammar_load_peg(handle, "a <- 'a'\nb <- 'b'\n".ptr, 0) == ParseStatus.PARSE_OK);
/// assert(parse_grammar_set_start(handle, "b".ptr, 0) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_grammar_set_start(ParseGrammar* grammar, const(char)* rule_name, size_t rule_name_len) @trusted {
	if (grammar is null || rule_name is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const name = sliceInput(rule_name, rule_name_len);
	immutable ruleId = parse.grammar.findRule(grammar.grammar, name);
	if (ruleId == parse.grammar.invalidRule) return ParseStatus.PARSE_ERR_NOT_FOUND;
	parse.grammar.setStartRule(grammar.grammar, ruleId);
	return ParseStatus.PARSE_OK;
}

/// Configures editor and incremental metadata on an existing rule in `grammar`.
///
/// Params:
///   grammar = Target grammar handle.
///   rule_name = Existing rule name pointer.
///   rule_name_len = Byte length of `rule_name` (`0` measures via NUL terminator).
///   role = `parse.grammar.RuleRole` value.
///   semantic_kind = `parse.grammar.SemanticKind` value.
///   delimiter_kind = `parse.grammar.DelimiterKind` value.
///   top_level = `parse.grammar.TopLevelPolicy` value.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// assert(parse_grammar_load_peg(handle, "block <- '{' '}'\n".ptr, 0) == ParseStatus.PARSE_OK);
/// assert(parse_grammar_set_rule_metadata(handle, "block".ptr, 0, 0, 0, 1, 1) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_grammar_set_rule_metadata(ParseGrammar* grammar, const(char)* rule_name, size_t rule_name_len, ubyte role, ubyte semantic_kind, ubyte delimiter_kind, ubyte top_level) @trusted {
	if (grammar is null || rule_name is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	if (role > parse.grammar.RuleRole.max || semantic_kind > parse.grammar.SemanticKind.max || delimiter_kind > parse.grammar.DelimiterKind.max || top_level > parse.grammar.TopLevelPolicy.max)
		return ParseStatus.PARSE_ERR_INVALID_ARG;
	const name = sliceInput(rule_name, rule_name_len);
	immutable ruleId = parse.grammar.findRule(grammar.grammar, name);
	if (ruleId == parse.grammar.invalidRule) return ParseStatus.PARSE_ERR_NOT_FOUND;
	parse.grammar.setRuleRole(grammar.grammar, ruleId, cast(parse.grammar.RuleRole) role);
	parse.grammar.setRuleSemantic(grammar.grammar, ruleId, cast(parse.grammar.SemanticKind) semantic_kind);
	parse.grammar.setRuleDelimiter(grammar.grammar, ruleId, cast(parse.grammar.DelimiterKind) delimiter_kind);
	parse.grammar.setRuleTopLevel(grammar.grammar, ruleId, cast(parse.grammar.TopLevelPolicy) top_level);
	return ParseStatus.PARSE_OK;
}

/// Appends a declarative `bad` -> `good` fix-it example to `grammar`.
///
/// Params:
///   grammar = Target grammar handle.
///   code = NUL-terminated diagnostic code.
///   message = NUL-terminated diagnostic message.
///   fix_title = NUL-terminated quick-fix title.
///   bad_template = NUL-terminated erroneous pattern.
///   good_template = NUL-terminated replacement template.
///   out_index = Optional pointer receiving the registered example index.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// size_t index = 0;
/// assert(parse_grammar_add_fixit(handle, "E1".ptr, "bad".ptr, "Fix".ptr, "a".ptr, "b".ptr, &index) == ParseStatus.PARSE_OK);
/// assert(index == 0);
/// ---
export extern(C) int parse_grammar_add_fixit(ParseGrammar* grammar, const(char)* code, const(char)* message, const(char)* fix_title, const(char)* bad_template, const(char)* good_template, size_t* out_index) @trusted {
	if (grammar is null || code is null || message is null || fix_title is null || bad_template is null || good_template is null)
		return ParseStatus.PARSE_ERR_INVALID_ARG;
	immutable index = parse.fixit.addExample(grammar.fixits, fp.string.sliceTerminated(code), fp.string.sliceTerminated(message), fp.string.sliceTerminated(fix_title), fp.string.sliceTerminated(bad_template), fp.string.sliceTerminated(good_template));
	if (index == fp.pointer.notFound) return ParseStatus.PARSE_ERR_OOM;
	if (out_index !is null) *out_index = index;
	return ParseStatus.PARSE_OK;
}

/// Adds a metavariable sample binding to an example previously added by `parse_grammar_add_fixit`.
///
/// Params:
///   grammar = Target grammar handle.
///   example_index = Index returned by `parse_grammar_add_fixit`.
///   var_name = NUL-terminated metavariable name without `$`.
///   sample_text = NUL-terminated concrete sample text.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// size_t index = 0;
/// assert(parse_grammar_add_fixit(handle, "E1".ptr, "bad".ptr, "Fix".ptr, "$name:id".ptr, "$name".ptr, &index) == ParseStatus.PARSE_OK);
/// assert(parse_grammar_add_fixit_sample(handle, index, "name".ptr, "foo".ptr) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_grammar_add_fixit_sample(ParseGrammar* grammar, size_t example_index, const(char)* var_name, const(char)* sample_text) @trusted {
	if (grammar is null || var_name is null || sample_text is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	if (example_index >= fp.dynarray.size(grammar.fixits.examples)) return ParseStatus.PARSE_ERR_NOT_FOUND;
	immutable added = parse.fixit.addSampleBinding(grammar.fixits, example_index, fp.string.sliceTerminated(var_name), fp.string.sliceTerminated(sample_text));
	return added ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_OOM;
}


// --- compilation, verification, and parsing ----------------------------------

/// Compiles `grammar` and all registered fix-it examples into an immutable `ParseCompiled` handle.
///
/// Params:
///   grammar = Source mutable grammar handle.
///   out_compiled = Receives the newly allocated `ParseCompiled*` on `PARSE_OK`.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto grammar = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(grammar);
/// assert(parse_grammar_load_peg(grammar, "start <- 'ok' !.\n".ptr, 0) == ParseStatus.PARSE_OK);
/// ParseCompiled* compiled = null;
/// assert(parse_grammar_compile(grammar, &compiled) == ParseStatus.PARSE_OK);
/// assert(compiled !is null);
/// parse_compiled_destroy(compiled);
/// ---
export extern(C) int parse_grammar_compile(const(ParseGrammar)* grammar, ParseCompiled** out_compiled) @trusted {
	if (out_compiled is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	*out_compiled = null;
	if (grammar is null) return ParseStatus.PARSE_ERR_INVALID_ARG;

	auto handle = fp.pointer.allocate!ParseCompiled(1);
	if (handle is null) return ParseStatus.PARSE_ERR_OOM;
	*handle = ParseCompiled.init;
	handle.compiled = parse.grammar.compileGrammar(grammar.grammar);
	if (!handle.compiled.ok) {
		parse_compiled_destroy(handle);
		return ParseStatus.PARSE_ERR_GRAMMAR;
	}
	if (!copyFixitSet(grammar.fixits, handle.examples)) {
		parse_compiled_destroy(handle);
		return ParseStatus.PARSE_ERR_OOM;
	}
	handle.table = parse.fixit.compileFixits(handle.compiled, handle.examples);
	if (!handle.table.ok) {
		parse_compiled_destroy(handle);
		return ParseStatus.PARSE_ERR_VERIFY;
	}
	*out_compiled = handle;
	return ParseStatus.PARSE_OK;
}

/// Releases all resources owned by `compiled` and frees the handle.
///
/// Params:
///   compiled = Compiled grammar handle to destroy (null is a no-op).
///
/// Examples:
/// ---
/// parse_compiled_destroy(null);
/// ---
export extern(C) void parse_compiled_destroy(ParseCompiled* compiled) @trusted {
	if (compiled is null) return;
	parse.grammar.free(compiled.compiled);
	parse.fixit.free(compiled.examples);
	parse.fixit.free(compiled.table);
	fp.pointer.free(compiled);
}

/// Returns the number of static grammar lint warnings produced when `compiled` was built.
///
/// Params:
///   compiled = Compiled grammar handle.
///
/// Returns: Static warning count, or `0` if `compiled` is null.
///
/// Examples:
/// ---
/// assert(parse_compiled_warning_count(null) == 0);
/// ---
export extern(C) size_t parse_compiled_warning_count(const(ParseCompiled)* compiled) @trusted {
	if (compiled is null) return 0;
	return fp.dynarray.size(compiled.compiled.warnings);
}

/// Runs build-time self-verification across all fix-it examples compiled into `compiled`.
///
/// Params:
///   compiled = Compiled grammar handle.
///
/// Returns: `PARSE_OK` if every fix-it example passed all checks, or `PARSE_ERR_VERIFY` / `PARSE_ERR_INVALID_ARG`.
///
/// Examples:
/// ---
/// assert(parse_compiled_verify_fixits(null) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_compiled_verify_fixits(const(ParseCompiled)* compiled) @trusted {
	if (compiled is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	auto report = parse.fixit.verifyFixits(compiled.compiled, compiled.examples, compiled.table);
	scope(exit) parse.fixit.free(report);
	return report.ok ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_VERIFY;
}

/// Parses `source` using `compiled` and stores the resulting ECRS CST and diagnostics in `out_tree`.
///
/// Params:
///   compiled = Compiled grammar handle.
///   source = UTF-8 source text pointer.
///   source_len = Byte length of `source` (`0` measures via NUL terminator when `source` is non-null).
///   out_tree = Receives the newly allocated `ParseTree*` on `PARSE_OK`.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto grammar = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(grammar);
/// assert(parse_grammar_load_peg(grammar, "start <- 'hi' !.\n".ptr, 0) == ParseStatus.PARSE_OK);
/// ParseCompiled* compiled = null;
/// assert(parse_grammar_compile(grammar, &compiled) == ParseStatus.PARSE_OK);
/// scope(exit) parse_compiled_destroy(compiled);
/// ParseTree* tree = null;
/// assert(parse_run(compiled, "hi".ptr, 2, &tree) == ParseStatus.PARSE_OK);
/// assert(parse_tree_is_ok(tree) == 1);
/// parse_tree_destroy(tree);
/// ---
export extern(C) int parse_run(const(ParseCompiled)* compiled, const(char)* source, size_t source_len, ParseTree** out_tree) @trusted {
	if (out_tree is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	*out_tree = null;
	if (compiled is null || source is null) return ParseStatus.PARSE_ERR_INVALID_ARG;

	auto handle = fp.pointer.allocate!ParseTree(1);
	if (handle is null) return ParseStatus.PARSE_ERR_OOM;
	*handle = ParseTree.init;
	const text = sliceInput(source, source_len);
	handle.result = parse.fixit.parseWithFixits(compiled.compiled, compiled.table, text);
	if (handle.result.allocationFailed) {
		parse_tree_destroy(handle);
		return ParseStatus.PARSE_ERR_OOM;
	}
	*out_tree = handle;
	return ParseStatus.PARSE_OK;
}

/// Applies an incremental byte-range edit to `tree` in place, reusing untouched ECRS CST entities whenever possible.
///
/// Params:
///   compiled = Compiled grammar handle.
///   tree = Existing `ParseTree*` updated in place.
///   start_byte = Inclusive byte offset of the edited range.
///   old_end_byte = Exclusive end byte offset in the previous text.
///   replacement = Replacement UTF-8 bytes (may be null when `replacement_len == 0`).
///   replacement_len = Byte length of `replacement`.
///   out_stats = Optional pointer receiving incremental reuse telemetry.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// assert(parse_reparse_incremental(null, null, 0, 0, null, 0, null) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_reparse_incremental(const(ParseCompiled)* compiled, ParseTree* tree, size_t start_byte, size_t old_end_byte, const(char)* replacement, size_t replacement_len, ParseIncrementalStats* out_stats) @trusted {
	if (compiled is null || tree is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const previous = parse.cst.sourceOf(tree.result.tree.store, tree.result.tree.root);
	if (start_byte > old_end_byte || old_end_byte > previous.length) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const replSlice = (replacement is null || replacement_len == 0) ? "" : replacement[0 .. replacement_len];

	parse.vm.ParseOptions options;
	options.advisor = parse.fixit.advisorFor(compiled.table);
	parse.vm.IncrementalStats stats;
	immutable updated = parse.vm.parseIncremental(compiled.compiled, tree.result.tree.store, tree.result.tree.root, parse.cst.SourceEdit(start_byte, old_end_byte, replSlice), stats, options);
	if (updated.allocationFailed) return ParseStatus.PARSE_ERR_OOM;
	tree.result.stepsExecuted = updated.stepsExecuted;
	tree.result.errorCount = updated.errorCount;
	tree.result.ok = updated.ok;
	if (out_stats !is null) {
		out_stats.reused_nodes = stats.reusedNodes;
		out_stats.reparsed_nodes = stats.reparsedNodes;
		out_stats.reparsed_bytes = stats.reparsedBytes;
		out_stats.total_bytes = stats.totalBytes;
		out_stats.fell_back_to_full = stats.fellBackToFull ? 1 : 0;
	}
	return ParseStatus.PARSE_OK;
}


// --- tree inspection, printing, and diagnostics ------------------------------

/// Releases the ECRS store and all diagnostics owned by `tree` and frees the handle.
///
/// Params:
///   tree = Tree handle to destroy (null is a no-op).
///
/// Examples:
/// ---
/// parse_tree_destroy(null);
/// ---
export extern(C) void parse_tree_destroy(ParseTree* tree) @trusted {
	if (tree is null) return;
	parse.vm.free(tree.result);
	fp.pointer.free(tree);
}

/// Returns `1` if `tree` parsed cleanly with zero syntax errors, otherwise `0`.
///
/// Params:
///   tree = Tree handle to inspect.
///
/// Returns: `1` on clean parse, `0` otherwise.
///
/// Examples:
/// ---
/// assert(parse_tree_is_ok(null) == 0);
/// ---
export extern(C) int parse_tree_is_ok(const(ParseTree)* tree) @trusted {
	if (tree is null) return 0;
	return tree.result.ok ? 1 : 0;
}

/// Returns the root CST `EntityId` of `tree`, or `0` (`invalidEntity`) if null or empty.
///
/// Params:
///   tree = Tree handle to inspect.
///
/// Returns: Root ECRS `EntityId`.
///
/// Examples:
/// ---
/// assert(parse_tree_root(null) == 0);
/// ---
export extern(C) uint parse_tree_root(const(ParseTree)* tree) @trusted {
	if (tree is null) return ecrs.registry.invalidEntity;
	return tree.result.tree.root;
}

/// Returns a pointer to the underlying `ecrs.context.Context` storing `tree`'s CST entities and diagnostics.
///
/// Params:
///   tree = Tree handle to inspect.
///
/// Returns: Opaque `void*` pointing to `ecrs.context.Context`, or null if `tree` is null.
///
/// Examples:
/// ---
/// assert(parse_tree_ecrs_context(null) is null);
/// ---
export extern(C) void* parse_tree_ecrs_context(ParseTree* tree) @trusted {
	if (tree is null) return null;
	return cast(void*) &tree.result.tree.store;
}

/// Returns the total number of CST entities reachable from `tree`'s root.
///
/// Params:
///   tree = Tree handle to inspect.
///
/// Returns: Total CST entity count.
///
/// Examples:
/// ---
/// assert(parse_tree_node_count(null) == 0);
/// ---
export extern(C) size_t parse_tree_node_count(const(ParseTree)* tree) @trusted {
	if (tree is null) return 0;
	return parse.cst.nodeCount(tree.result.tree.store, tree.result.tree.root);
}

/// Populates `out_info` with the Green/Red CST attributes of `entity_id`.
///
/// Params:
///   tree = Tree handle to inspect.
///   entity_id = CST entity id inside `tree`.
///   out_info = Destination struct.
///
/// Returns: `PARSE_OK` on success, or `PARSE_ERR_INVALID_ARG` / `PARSE_ERR_NOT_FOUND`.
///
/// Examples:
/// ---
/// ParseNodeInfo info;
/// assert(parse_tree_node_info(null, 1, &info) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_tree_node_info(const(ParseTree)* tree, uint entity_id, ParseNodeInfo* out_info) @trusted {
	if (tree is null || out_info is null || entity_id == ecrs.registry.invalidEntity)
		return ParseStatus.PARSE_ERR_INVALID_ARG;
	const found = ecrs.context.findComponent!(parse.cst.SyntaxNode)(tree.result.tree.store, entity_id);
	if (found is null) return ParseStatus.PARSE_ERR_NOT_FOUND;
	immutable span = parse.cst.spanOf(tree.result.tree.store, entity_id);
	const kids = parse.cst.childrenOf(tree.result.tree.store, entity_id);
	out_info.entity_id = entity_id;
	out_info.parent_id = parse.cst.parentOf(tree.result.tree.store, entity_id);
	out_info.rule_id = found.ruleId;
	out_info.child_count = cast(uint) kids.length;
	out_info.start_byte = span.startByte;
	out_info.end_byte = span.endByte;
	out_info.token_kind = found.tokenKind;
	out_info.node_kind = cast(ubyte) found.kind;
	out_info.flags = found.flags;
	return ParseStatus.PARSE_OK;
}

/// Returns the `index`-th child `EntityId` of `entity_id`, or `0` if out of bounds.
///
/// Params:
///   tree = Tree handle to inspect.
///   entity_id = Parent CST entity id.
///   index = Zero-based child index.
///
/// Returns: Child `EntityId`, or `0` (`invalidEntity`).
///
/// Examples:
/// ---
/// assert(parse_tree_child_at(null, 1, 0) == 0);
/// ---
export extern(C) uint parse_tree_child_at(const(ParseTree)* tree, uint entity_id, size_t index) @trusted {
	if (tree is null) return ecrs.registry.invalidEntity;
	const kids = parse.cst.childrenOf(tree.result.tree.store, entity_id);
	if (index >= kids.length) return ecrs.registry.invalidEntity;
	return kids[index];
}

/// Returns the deepest CST `EntityId` covering `byte_offset`, or `0` if `tree` is null.
///
/// Params:
///   tree = Tree handle to inspect.
///   byte_offset = UTF-8 byte offset within the document.
///
/// Returns: Deepest matching `EntityId`.
///
/// Examples:
/// ---
/// assert(parse_tree_node_at_offset(null, 0) == 0);
/// ---
export extern(C) uint parse_tree_node_at_offset(const(ParseTree)* tree, size_t byte_offset) @trusted {
	if (tree is null) return ecrs.registry.invalidEntity;
	return parse.cst.nodeAtOffset(tree.result.tree.store, tree.result.tree.root, byte_offset);
}

/// Reconstructs the verbatim source text of `tree` into a NUL-terminated heap buffer; free with `parse_string_free`.
///
/// Params:
///   tree = Tree handle to print.
///   out_text = Receives the newly allocated NUL-terminated UTF-8 string.
///   out_len = Optional pointer receiving the byte length excluding the NUL terminator.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// char* printed = null;
/// assert(parse_tree_print_lossless(null, &printed, null) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_tree_print_lossless(const(ParseTree)* tree, char** out_text, size_t* out_len) @trusted {
	if (out_text is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	*out_text = null;
	if (out_len !is null) *out_len = 0;
	if (tree is null) return ParseStatus.PARSE_ERR_INVALID_ARG;

	std.typecons.Nullable!(fp.string.String) printed;
	printed = parse.cst.printLossless(tree.result.tree.store, tree.result.tree.root);
	if (printed.isNull) return ParseStatus.PARSE_ERR_OOM;
	scope(exit) fp.string.free(printed.get);
	return exportHeapString(fp.string.slice(printed.get), out_text, out_len);
}

/// Returns the number of diagnostics attached to `tree`.
///
/// Params:
///   tree = Tree handle to inspect.
///
/// Returns: Diagnostic count.
///
/// Examples:
/// ---
/// assert(parse_tree_diagnostic_count(null) == 0);
/// ---
export extern(C) size_t parse_tree_diagnostic_count(const(ParseTree)* tree) @trusted {
	if (tree is null) return 0;
	return parse.cst.diagnosticsOf(tree.result.tree.store, tree.result.tree.root).length;
}

/// Populates `out_diag` with borrowed views into the `index`-th diagnostic stored on `tree`.
///
/// Params:
///   tree = Tree handle to inspect.
///   index = Zero-based diagnostic index.
///   out_diag = Destination struct.
///
/// Returns: `PARSE_OK`, `PARSE_ERR_INVALID_ARG`, or `PARSE_ERR_NOT_FOUND`.
///
/// Examples:
/// ---
/// ParseDiagnosticInfo info;
/// assert(parse_tree_diagnostic_at(null, 0, &info) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_tree_diagnostic_at(const(ParseTree)* tree, size_t index, ParseDiagnosticInfo* out_diag) @trusted {
	if (tree is null || out_diag is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	*out_diag = ParseDiagnosticInfo.init;
	const list = parse.cst.diagnosticsOf(tree.result.tree.store, tree.result.tree.root);
	if (index >= list.length) return ParseStatus.PARSE_ERR_NOT_FOUND;
	const info = ecrs.context.findComponent!(parse.cst.DiagnosticInfo)(tree.result.tree.store, list[index]);
	if (info is null) return ParseStatus.PARSE_ERR_NOT_FOUND;

	out_diag.start_byte = info.startByte;
	out_diag.end_byte = info.endByte;
	out_diag.code = info.code.ptr;
	out_diag.code_len = fp.string.size(info.code);
	out_diag.message = info.message.ptr;
	out_diag.message_len = fp.string.size(info.message);
	out_diag.severity = cast(ubyte) info.severity;
	if (fp.dynarray.size(info.fixes) > 0 && fp.dynarray.size(info.fixes[0].edits) > 0) {
		const fix = &info.fixes[0];
		const edit = &fix.edits[0];
		out_diag.has_fix = 1;
		out_diag.fix_title = fix.title.ptr;
		out_diag.fix_title_len = fp.string.size(fix.title);
		out_diag.fix_replacement = edit.replacement.ptr;
		out_diag.fix_replacement_len = fp.string.size(edit.replacement);
		out_diag.fix_start_byte = edit.startByte;
		out_diag.fix_end_byte = edit.endByte;
	}
	return ParseStatus.PARSE_OK;
}

/// Renders all diagnostics of `tree` via `libdiagnose` into a newly allocated NUL-terminated UTF-8 string; free with `parse_string_free`.
///
/// Params:
///   tree = Tree handle to render.
///   filename = NUL-terminated display filename.
///   use_ansi = Non-zero for ANSI color escapes, zero for plain ASCII output.
///   out_text = Receives the newly allocated UTF-8 string.
///   out_len = Optional pointer receiving the byte length excluding the NUL terminator.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// char* rendered = null;
/// assert(parse_tree_render_diagnostics(null, "a.doir".ptr, 0, &rendered, null) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_tree_render_diagnostics(const(ParseTree)* tree, const(char)* filename, int use_ansi, char** out_text, size_t* out_len) @trusted {
	if (out_text is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	*out_text = null;
	if (out_len !is null) *out_len = 0;
	if (tree is null || filename is null) return ParseStatus.PARSE_ERR_INVALID_ARG;

	immutable colorMode = use_ansi != 0 ? diagnose.render.ColorMode.ansi : diagnose.render.ColorMode.plain;
	immutable charSet = use_ansi != 0 ? diagnose.render.CharSet.unicode : diagnose.render.CharSet.ascii;
	std.typecons.Nullable!(fp.string.String) rendered;
	rendered = parse.editor.renderDiagnostics(fp.string.sliceTerminated(filename), tree.result.tree.store, tree.result.tree.root, diagnose.render.RenderConfig(4, colorMode, charSet));
	if (rendered.isNull) return ParseStatus.PARSE_ERR_OOM;
	scope(exit) fp.string.free(rendered.get);
	return exportHeapString(fp.string.slice(rendered.get), out_text, out_len);
}

/// Frees a heap string returned by `parse_tree_print_lossless` or `parse_tree_render_diagnostics`.
///
/// Params:
///   text = String pointer to release (null is a no-op).
///
/// Examples:
/// ---
/// parse_string_free(null);
/// ---
export extern(C) void parse_string_free(char* text) @trusted {
	if (text is null) return;
	fp.pointer.free(text);
}


// --- helpers -----------------------------------------------------------------

private const(char)[] sliceInput(const(char)* pointer, size_t length) @trusted {
	if (length != 0) return pointer[0 .. length];
	return fp.string.sliceTerminated(pointer);
}

private int exportHeapString(const(char)[] text, char** outText, size_t* outLength) @trusted {
	char* buffer = fp.pointer.allocate!char(text.length + 1);
	if (buffer is null) return ParseStatus.PARSE_ERR_OOM;
	if (text.length > 0) fp.lifecycle.copy(buffer[0 .. text.length], text);
	buffer[text.length] = '\0';
	*outText = buffer;
	if (outLength !is null) *outLength = text.length;
	return ParseStatus.PARSE_OK;
}

private bool copyFixitSet(ref const parse.fixit.FixitSet source, ref parse.fixit.FixitSet target) @trusted {
	foreach (i; 0 .. fp.dynarray.size(source.examples)) {
		const example = &source.examples[i];
		immutable index = parse.fixit.addExample(target, fp.string.slice(example.code), fp.string.slice(example.message), fp.string.slice(example.fixTitle), fp.string.slice(example.badTemplate), fp.string.slice(example.goodTemplate), example.tier);
		if (index == fp.pointer.notFound) return false;
		foreach (j; 0 .. fp.dynarray.size(example.samples)) {
			if (!parse.fixit.addSampleBinding(target, index, fp.string.slice(example.samples[j].name), fp.string.slice(example.samples[j].sampleText)))
				return false;
		}
	}
	return true;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	// End-to-end C ABI lifecycle: load DOIR PEG, add fix-it, compile, verify, parse, inspect ECRS CST, incremental reparse, render diagnostics, and free cleanly.
	static immutable string doirPeg = import("doir.peg");
	auto grammar = parse_grammar_create();
	assert(grammar !is null, "grammar handle creates");
	scope(exit) parse_grammar_destroy(grammar);

	assert(parse_grammar_load_peg(grammar, doirPeg.ptr, doirPeg.length) == ParseStatus.PARSE_OK, "doir.peg loads through C ABI");
	assert(parse_grammar_set_rule_metadata(grammar, "Block".ptr, 5, 0, 0, cast(ubyte) parse.grammar.DelimiterKind.braces, 0) == ParseStatus.PARSE_OK, "Block metadata configures");

	size_t exampleIndex = 0;
	assert(parse_grammar_add_fixit(grammar, "D001".ptr, "DOIR declarations require `: Type`".ptr, "Insert `: _`".ptr, "$name:Identifier = $value:Constant".ptr, "$name : _ = $value".ptr, &exampleIndex) == ParseStatus.PARSE_OK, "fix-it registers");
	assert(parse_grammar_add_fixit_sample(grammar, exampleIndex, "name".ptr, "x".ptr) == ParseStatus.PARSE_OK, "name sample binds");
	assert(parse_grammar_add_fixit_sample(grammar, exampleIndex, "value".ptr, "1".ptr) == ParseStatus.PARSE_OK, "value sample binds");

	ParseCompiled* compiled = null;
	assert(parse_grammar_compile(grammar, &compiled) == ParseStatus.PARSE_OK, "grammar and fix-its compile");
	scope(exit) parse_compiled_destroy(compiled);
	assert(parse_compiled_verify_fixits(compiled) == ParseStatus.PARSE_OK, "fix-its pass self-verification via C ABI");

	static immutable string validSource = "f : () -> std.u8 = {\n\tx : std.u8 = 1\n}\n";
	ParseTree* tree = null;
	assert(parse_run(compiled, validSource.ptr, validSource.length, &tree) == ParseStatus.PARSE_OK, "valid DOIR parses via C ABI");
	scope(exit) parse_tree_destroy(tree);
	assert(parse_tree_is_ok(tree) == 1, "valid DOIR reports ok");
	assert(parse_tree_ecrs_context(tree) !is null, "underlying ECRS context is exposed");
	assert(parse_tree_node_count(tree) > 1, "ECRS tree contains parsed CST entities");

	ParseNodeInfo rootInfo;
	assert(parse_tree_node_info(tree, parse_tree_root(tree), &rootInfo) == ParseStatus.PARSE_OK, "root node info reads");
	assert(rootInfo.end_byte == validSource.length, "root node spans entire input");

	char* printed = null;
	size_t printedLen = 0;
	assert(parse_tree_print_lossless(tree, &printed, &printedLen) == ParseStatus.PARSE_OK, "lossless print succeeds");
	scope(exit) parse_string_free(printed);
	assert(printedLen == validSource.length, "printed length matches source");
	assert(printed[0 .. printedLen] == validSource, "printed text matches verbatim");

	ParseIncrementalStats stats;
	immutable onePos = fp.string.find(validSource, "1", 0);
	assert(parse_reparse_incremental(compiled, tree, onePos, onePos + 1, "99".ptr, 2, &stats) == ParseStatus.PARSE_OK, "incremental reparse succeeds via C ABI");
	assert(stats.fell_back_to_full == 0, "block edit stays incremental through C ABI");
	assert(stats.reused_nodes > 0, "outer ECRS nodes reused");

	ParseTree* badTree = null;
	assert(parse_run(compiled, "x = 1".ptr, 5, &badTree) == ParseStatus.PARSE_OK, "broken input parses with recovery");
	scope(exit) parse_tree_destroy(badTree);
	assert(parse_tree_is_ok(badTree) == 0, "broken input reports not ok");
	assert(parse_tree_diagnostic_count(badTree) == 1, "one fix-it diagnostic recorded");

	ParseDiagnosticInfo diagnostic;
	assert(parse_tree_diagnostic_at(badTree, 0, &diagnostic) == ParseStatus.PARSE_OK, "diagnostic reads");
	assert(diagnostic.has_fix == 1, "diagnostic carries synthesized quick-fix");
	assert(diagnostic.fix_replacement[0 .. diagnostic.fix_replacement_len] == "x : _ = 1", "quick-fix text matches");

	char* rendered = null;
	size_t renderedLen = 0;
	assert(parse_tree_render_diagnostics(badTree, "bad.doir".ptr, 0, &rendered, &renderedLen) == ParseStatus.PARSE_OK, "libdiagnose renders via C ABI");
	scope(exit) parse_string_free(rendered);
	assert(renderedLen > 0, "rendered diagnostic is non-empty");
}
