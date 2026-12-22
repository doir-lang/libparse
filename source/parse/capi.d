/// Thin C99 embedding ABI (`libparse`, matching `include/libparse.h`) exposing grammar loading, fix-it compilation and self-verification, ECRS-backed lossless CST parsing, incremental reparsing, CST navigation, and `libdiagnose` rendering.
module parse.capi;

static import diagnose.render;
static import ecrs.context;
static import ecrs.registry;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import parse.action;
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
	PARSE_ERR_ACTION = 6, /// Action binding failed or an action callback aborted traversal.
}

/// Opaque mutable grammar builder handle (`parse_grammar_t`).
extern(C) struct ParseGrammar {
	parse.grammar.Grammar grammar; /// Mutable grammar IR (including declarative `.peg` and programmatically added fix-its).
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
	ushort token_kind; /// Leaf token kind, `UINT16_MAX - 1` for a backtick keyword, or `UINT16_MAX`.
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

/// C-ABI rule action metadata matching `parse_rule_action_info_t`.
extern(C) struct ParseRuleActionInfo {
	uint rule_id; /// Grammar `RuleId`.
	ubyte action_kind; /// `parse.grammar.ActionKind`.
	const(char)* action_name; /// Borrowed `@action(name)` or inline dialect tag, or null.
	size_t action_name_len; /// Byte length of `action_name`.
	const(char)* action_source; /// Borrowed verbatim inline `{ ... }` source payload, or null.
	size_t action_source_len; /// Byte length of `action_source`.
}

/// C-ABI action invocation payload matching `parse_action_context_t`.
extern(C) struct ParseActionContext {
	void* ecrs_context; /// Mutable `ecrs.context.Context*` holding the CST and semantic components.
	uint root_id; /// Document root `EntityId`.
	uint entity_id; /// Current CST node `EntityId`.
	uint rule_id; /// Grammar `RuleId`.
	const(char)* text; /// Exact UTF-8 slice pointer for `entity_id`.
	size_t text_len; /// Byte length of `text`.
	const(char)* action_name; /// Rule `@action(name)` or dialect tag, or null.
	size_t action_name_len; /// Byte length of `action_name`.
	const(char)* action_source; /// Verbatim inline `{ ... }` action source, or null.
	size_t action_source_len; /// Byte length of `action_source`.
	void* user_data; /// Opaque pointer registered with the callback.
}

/// C-ABI semantic action callback signature matching `parse_action_fn`.
alias ParseActionFn = extern(C) int function(const(ParseActionContext)* context) @nogc nothrow;

/// Internal C action binding entry stored inside `ParseActions`.
struct CActionBinding {
	fp.string.String name; /// Owned action name.
	ParseActionFn callback = null; /// Registered C callback.
	void* userData = null; /// Caller-supplied opaque pointer.
}

/// Opaque C-ABI semantic action registry handle (`parse_actions_t`).
extern(C) struct ParseActions {
	fp.dynarray.DynamicArray!CActionBinding entries; /// Registered named action callbacks.
	CActionBinding inlineEntry; /// Optional dynamic callback for inline `{ ... }` action blocks.
	bool hasInline = false; /// True when `inlineEntry.callback` is installed.
}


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

/// Attaches a named semantic action hook (`@action(name)`) to an existing rule in `grammar`.
///
/// Params:
///   grammar = Target grammar handle.
///   rule_name = Existing rule name pointer.
///   rule_name_len = Byte length of `rule_name` (`0` measures via NUL terminator).
///   action_name = Action name pointer (null or empty clears the rule's action).
///   action_name_len = Byte length of `action_name` (`0` measures via NUL terminator when non-null).
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto handle = parse_grammar_create();
/// scope(exit) parse_grammar_destroy(handle);
/// assert(parse_grammar_load_peg(handle, "num <- [0-9]+\n".ptr, 0) == ParseStatus.PARSE_OK);
/// assert(parse_grammar_set_rule_action(handle, "num".ptr, 3, "evalNum".ptr, 7) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_grammar_set_rule_action(ParseGrammar* grammar, const(char)* rule_name, size_t rule_name_len, const(char)* action_name, size_t action_name_len) @trusted {
	if (grammar is null || rule_name is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const ruleSlice = sliceInput(rule_name, rule_name_len);
	immutable ruleId = parse.grammar.findRule(grammar.grammar, ruleSlice);
	if (ruleId == parse.grammar.invalidRule) return ParseStatus.PARSE_ERR_NOT_FOUND;
	const actionSlice = action_name is null ? null : sliceInput(action_name, action_name_len);
	return parse.grammar.setRuleAction(grammar.grammar, ruleId, actionSlice) ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_OOM;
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
	immutable index = parse.fixit.addExample(grammar.grammar.fixits, fp.string.sliceTerminated(code), fp.string.sliceTerminated(message), fp.string.sliceTerminated(fix_title), fp.string.sliceTerminated(bad_template), fp.string.sliceTerminated(good_template));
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
	if (example_index >= fp.dynarray.size(grammar.grammar.fixits.examples)) return ParseStatus.PARSE_ERR_NOT_FOUND;
	immutable added = parse.fixit.addSampleBinding(grammar.grammar.fixits, example_index, fp.string.sliceTerminated(var_name), fp.string.sliceTerminated(sample_text));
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
	if (!copyFixitSet(grammar.grammar.fixits, handle.examples)) {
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

/// Inspects the semantic action metadata (`@action(name)` or verbatim inline `{ ... }` source) of `rule_id` in `compiled`.
///
/// Params:
///   compiled = Compiled grammar handle.
///   rule_id = Grammar rule id.
///   out_info = Output `ParseRuleActionInfo` populated on `PARSE_OK`.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// ParseRuleActionInfo info;
/// assert(parse_compiled_rule_action(null, 0, &info) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_compiled_rule_action(const(ParseCompiled)* compiled, uint rule_id, ParseRuleActionInfo* out_info) @trusted {
	if (compiled is null || out_info is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	if (rule_id >= fp.dynarray.size(compiled.compiled.rules)) return ParseStatus.PARSE_ERR_NOT_FOUND;
	const rule = &compiled.compiled.rules[rule_id];
	*out_info = ParseRuleActionInfo.init;
	out_info.rule_id = rule_id;
	out_info.action_kind = cast(ubyte) rule.actionKind;
	out_info.action_name = fp.string.size(rule.actionName) > 0 ? fp.string.slice(rule.actionName).ptr : null;
	out_info.action_name_len = fp.string.size(rule.actionName);
	out_info.action_source = fp.string.size(rule.actionSource) > 0 ? fp.string.slice(rule.actionSource).ptr : null;
	out_info.action_source_len = fp.string.size(rule.actionSource);
	return ParseStatus.PARSE_OK;
}

/// Allocates a new C-ABI `ParseActions` registry handle; release with `parse_actions_destroy`.
///
/// Returns: Newly allocated `ParseActions*`, or null on allocation refusal.
///
/// Examples:
/// ---
/// auto actions = parse_actions_create();
/// assert(actions !is null);
/// parse_actions_destroy(actions);
/// ---
export extern(C) ParseActions* parse_actions_create() @trusted {
	auto handle = fp.pointer.allocate!ParseActions(1);
	if (handle is null) return null;
	*handle = ParseActions.init;
	return handle;
}

/// Releases all entries owned by `actions` and frees the handle.
///
/// Params:
///   actions = Action registry handle to destroy (null is a no-op).
///
/// Examples:
/// ---
/// parse_actions_destroy(null);
/// ---
export extern(C) void parse_actions_destroy(ParseActions* actions) @trusted {
	if (actions is null) return;
	fp.dynarray.free(actions.entries);
	fp.string.free(actions.inlineEntry.name);
	fp.pointer.free(actions);
}

/// Registers or replaces a C-ABI callback for `@action(action_name)`.
///
/// Params:
///   actions = Target action registry handle.
///   action_name = Action name pointer.
///   action_name_len = Byte length of `action_name` (`0` measures via NUL terminator).
///   callback = Non-null C action callback.
///   user_data = Optional caller pointer passed in `ParseActionContext.user_data`.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// static extern(C) int noopAction(const(ParseActionContext)* context) @nogc nothrow { return 0; }
/// auto actions = parse_actions_create();
/// scope(exit) parse_actions_destroy(actions);
/// assert(parse_actions_register(actions, "hit".ptr, 3, &noopAction, null) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_actions_register(ParseActions* actions, const(char)* action_name, size_t action_name_len, ParseActionFn callback, void* user_data) @trusted {
	if (actions is null || action_name is null || callback is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	const nameSlice = sliceInput(action_name, action_name_len);
	if (nameSlice.length == 0) return ParseStatus.PARSE_ERR_INVALID_ARG;
	foreach (i; 0 .. fp.dynarray.size(actions.entries)) {
		if (fp.string.equal(actions.entries[i].name, nameSlice)) {
			actions.entries[i].callback = callback;
			actions.entries[i].userData = user_data;
			return ParseStatus.PARSE_OK;
		}
	}
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(nameSlice);
	if (copied.isNull) return ParseStatus.PARSE_ERR_OOM;
	CActionBinding entry;
	entry.name = copied.get;
	entry.callback = callback;
	entry.userData = user_data;
	return fp.dynarray.pushBack(actions.entries, entry) ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_OOM;
}

/// Installs or clears the C-ABI callback invoked for inline `{ ... }` action blocks.
///
/// Params:
///   actions = Target action registry handle.
///   callback = C callback receiving `ParseActionContext.action_source` (or null to clear).
///   user_data = Optional caller pointer passed in `ParseActionContext.user_data`.
///
/// Returns: `ParseStatus` result code.
///
/// Examples:
/// ---
/// auto actions = parse_actions_create();
/// scope(exit) parse_actions_destroy(actions);
/// assert(parse_actions_set_inline_handler(actions, null, null) == ParseStatus.PARSE_OK);
/// ---
export extern(C) int parse_actions_set_inline_handler(ParseActions* actions, ParseActionFn callback, void* user_data) @trusted {
	if (actions is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	actions.inlineEntry.callback = callback;
	actions.inlineEntry.userData = user_data;
	actions.hasInline = callback !is null;
	return ParseStatus.PARSE_OK;
}

/// Binds `actions` against `compiled` and runs matching callbacks across the ECRS CST in `tree`.
///
/// Params:
///   compiled = Compiled grammar handle.
///   actions = Action registry handle.
///   tree = Parsed tree handle whose ECRS store is traversed.
///   traversal_order = `parse.action.TraversalOrder` (`0` = bottom-up, `1` = top-down).
///   error_policy = `parse.action.ErrorPolicy` (`0` = skip error leaves, `1` = skip error subtrees, `2` = visit all).
///   out_invoked = Optional pointer receiving the number of invoked callbacks.
///
/// Returns: `ParseStatus` result code (`PARSE_ERR_ACTION` if binding fails or a callback returns `PARSE_ACTION_ABORT`).
///
/// Examples:
/// ---
/// assert(parse_tree_run_actions(null, null, null, 0, 0, null) == ParseStatus.PARSE_ERR_INVALID_ARG);
/// ---
export extern(C) int parse_tree_run_actions(const(ParseCompiled)* compiled, const(ParseActions)* actions, ParseTree* tree, ubyte traversal_order, ubyte error_policy, size_t* out_invoked) @trusted {
	if (compiled is null || actions is null || tree is null) return ParseStatus.PARSE_ERR_INVALID_ARG;
	if (traversal_order > parse.action.TraversalOrder.max || error_policy > parse.action.ErrorPolicy.max)
		return ParseStatus.PARSE_ERR_INVALID_ARG;

	parse.action.ActionRegistry registry;
	scope(exit) parse.action.free(registry);
	foreach (i; 0 .. fp.dynarray.size(actions.entries)) {
		const binding = &actions.entries[i];
		if (!parse.action.registerAction(registry, fp.string.slice(binding.name), &cActionTrampoline, cast(void*) binding))
			return ParseStatus.PARSE_ERR_OOM;
	}
	if (actions.hasInline)
		parse.action.setInlineHandler(registry, &cActionTrampoline, cast(void*) &actions.inlineEntry);

	immutable run = parse.action.runActions(registry, compiled.compiled, tree.result.tree.store, tree.result.tree.root, cast(parse.action.TraversalOrder) traversal_order, cast(parse.action.ErrorPolicy) error_policy);
	if (out_invoked !is null) *out_invoked = run.actionsInvoked;
	return run.ok ? ParseStatus.PARSE_OK : ParseStatus.PARSE_ERR_ACTION;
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
	immutable updated = parse.vm.parseIncremental(compiled.compiled, tree.result.tree.store, tree.result.tree.root, parse.cst.SourceEdit(start_byte, old_end_byte, replSlice), options);
	if (updated.allocationFailed) return ParseStatus.PARSE_ERR_OOM;
	tree.result.stepsExecuted = updated.stepsExecuted;
	tree.result.errorCount = updated.errorCount;
	tree.result.ok = updated.ok;
	if (out_stats !is null) {
		out_stats.reused_nodes = updated.stats.reusedNodes;
		out_stats.reparsed_nodes = updated.stats.reparsedNodes;
		out_stats.reparsed_bytes = updated.stats.reparsedBytes;
		out_stats.total_bytes = updated.stats.totalBytes;
		out_stats.fell_back_to_full = updated.stats.fellBackToFull ? 1 : 0;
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

/// Looks up a compiled named CST child field id by name, returning `ushort.max` (`UINT16_MAX`) if absent.
///
/// Params:
///   compiled = Compiled grammar handle.
///   field_name = Field name pointer.
///   field_name_len = Byte length of `field_name` (`0` measures via NUL terminator).
///
/// Returns: Compiled field id, or `ushort.max`.
///
/// Examples:
/// ---
/// assert(parse_compiled_field_id(null, "name".ptr, 4) == ushort.max);
/// ---
export extern(C) ushort parse_compiled_field_id(const(ParseCompiled)* compiled, const(char)* field_name, size_t field_name_len) @trusted {
	if (compiled is null || field_name is null) return parse.grammar.invalidField;
	return parse.grammar.findCompiledField(compiled.compiled, sliceInput(field_name, field_name_len));
}

/// Returns the named child field id attached to `entity_id` in `tree`, or `ushort.max` if unlabeled.
///
/// Params:
///   tree = Tree handle to inspect.
///   entity_id = CST node entity id.
///
/// Returns: Field id on `entity_id`, or `ushort.max`.
///
/// Examples:
/// ---
/// assert(parse_tree_node_field(null, 0) == ushort.max);
/// ---
export extern(C) ushort parse_tree_node_field(const(ParseTree)* tree, uint entity_id) @trusted {
	if (tree is null) return parse.grammar.invalidField;
	return parse.cst.fieldOf(tree.result.tree.store, cast(ecrs.registry.EntityId) entity_id);
}

/// Returns the `occurrence`-th direct child of `entity_id` labeled with `field_id`, or `uint.max` (`UINT32_MAX`) if absent.
///
/// Params:
///   tree = Tree handle to inspect.
///   entity_id = Parent CST node entity id.
///   field_id = Field id returned by `parse_compiled_field_id`.
///   occurrence = Zero-based match index when repeated.
///
/// Returns: Child entity id, or `uint.max`.
///
/// Examples:
/// ---
/// assert(parse_tree_child_by_field(null, 0, 0, 0) == uint.max);
/// ---
export extern(C) uint parse_tree_child_by_field(const(ParseTree)* tree, uint entity_id, ushort field_id, size_t occurrence) @trusted {
	if (tree is null) return uint.max;
	immutable child = parse.cst.findChildByField(tree.result.tree.store, cast(ecrs.registry.EntityId) entity_id, field_id, occurrence);
	return child == ecrs.registry.invalidEntity ? uint.max : cast(uint) child;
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

private parse.action.ActionStatus cActionTrampoline(ref ecrs.context.Context store, ref const parse.action.ActionContext context) @trusted {
	const binding = cast(const(CActionBinding)*) context.userData;
	if (binding is null || binding.callback is null) return parse.action.ActionStatus.abort;
	ParseActionContext payload;
	payload.ecrs_context = cast(void*) &store;
	payload.root_id = cast(uint) context.root;
	payload.entity_id = cast(uint) context.entity;
	payload.rule_id = context.ruleId;
	payload.text = context.text.length > 0 ? context.text.ptr : null;
	payload.text_len = context.text.length;
	payload.action_name = context.actionName.length > 0 ? context.actionName.ptr : null;
	payload.action_name_len = context.actionName.length;
	payload.action_source = context.actionSource.length > 0 ? context.actionSource.ptr : null;
	payload.action_source_len = context.actionSource.length;
	payload.user_data = cast(void*) binding.userData;
	immutable status = binding.callback(&payload);
	if (status == cast(int) parse.action.ActionStatus.skipChildren) return parse.action.ActionStatus.skipChildren;
	if (status == cast(int) parse.action.ActionStatus.ok) return parse.action.ActionStatus.ok;
	return parse.action.ActionStatus.abort;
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

	// C-ABI named `@action(name)` and inline `{ ... }` action dispatch + metadata inspection.
	static extern(C) int countAction(const(ParseActionContext)* context) @nogc nothrow {
		auto total = cast(size_t*) context.user_data;
		(*total) += context.text_len;
		return 0;
	}

	auto actGrammar = parse_grammar_create();
	assert(actGrammar !is null, "action grammar creates");
	scope(exit) parse_grammar_destroy(actGrammar);
	static immutable string actPeg = "prog <- word+ !.\n@action(countWord)\n@token\nword <- [a-z]+\n";
	assert(parse_grammar_load_peg(actGrammar, actPeg.ptr, actPeg.length) == ParseStatus.PARSE_OK, "action PEG loads via C ABI");
	ParseCompiled* actCompiled = null;
	assert(parse_grammar_compile(actGrammar, &actCompiled) == ParseStatus.PARSE_OK, "action grammar compiles");
	scope(exit) parse_compiled_destroy(actCompiled);

	ParseRuleActionInfo actionInfo;
	assert(parse_compiled_rule_action(actCompiled, 1, &actionInfo) == ParseStatus.PARSE_OK, "rule action metadata queries via C ABI");
	assert(actionInfo.action_kind == cast(ubyte) parse.grammar.ActionKind.named, "rule reports named action kind");
	assert(actionInfo.action_name[0 .. actionInfo.action_name_len] == "countWord", "rule reports @action name");

	ParseTree* actTree = null;
	assert(parse_run(actCompiled, "abc".ptr, 3, &actTree) == ParseStatus.PARSE_OK, "action sample parses");
	scope(exit) parse_tree_destroy(actTree);

	auto actions = parse_actions_create();
	assert(actions !is null, "C action registry creates");
	scope(exit) parse_actions_destroy(actions);
	size_t totalBytes = 0;
	assert(parse_actions_register(actions, "countWord".ptr, 9, &countAction, &totalBytes) == ParseStatus.PARSE_OK, "C action registers");
	size_t invoked = 0;
	assert(parse_tree_run_actions(actCompiled, actions, actTree, 0, 0, &invoked) == ParseStatus.PARSE_OK, "C actions run over ECRS CST");
	assert(invoked == 1, "one word action invoked");
	assert(totalBytes == 3, "C action saw exact 3-byte token slice");

	// Declarative `@fixit` inside `.peg` loads, compiles, self-verifies, and triggers through C ABI without calling `parse_grammar_add_fixit`.
	auto pegFixGrammar = parse_grammar_create();
	assert(pegFixGrammar !is null, "declarative fix-it C grammar creates");
	scope(exit) parse_grammar_destroy(pegFixGrammar);
	static immutable string pegWithFixit =
		"prog <- 'let' ' ' ident ' ' '=' ' ' num !.\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@token\nnum <- [0-9]+\n" ~
		"@fixit(C001) {\n" ~
		"	bad:     \"let $name:ident := $value:num\"\n" ~
		"	good:    \"let $name = $value\"\n" ~
		"	message: \"use `=` instead of `:=`\"\n" ~
		"	title:   \"Replace `:=` with `=`\"\n" ~
		"	sample:  name = \"x\", value = \"1\"\n" ~
		"}\n";
	assert(parse_grammar_load_peg(pegFixGrammar, pegWithFixit.ptr, pegWithFixit.length) == ParseStatus.PARSE_OK, ".peg with @fixit loads via C ABI");
	ParseCompiled* pegFixCompiled = null;
	assert(parse_grammar_compile(pegFixGrammar, &pegFixCompiled) == ParseStatus.PARSE_OK, ".peg with @fixit compiles via C ABI");
	scope(exit) parse_compiled_destroy(pegFixCompiled);
	assert(parse_compiled_verify_fixits(pegFixCompiled) == ParseStatus.PARSE_OK, "declarative .peg @fixit self-verifies via C ABI");
	ParseTree* pegFixTree = null;
	assert(parse_run(pegFixCompiled, "let item := 7".ptr, 13, &pegFixTree) == ParseStatus.PARSE_OK, "broken input runs against declarative .peg @fixit");
	scope(exit) parse_tree_destroy(pegFixTree);
	assert(parse_tree_is_ok(pegFixTree) == 0, "broken input reports diagnostic");
	ParseDiagnosticInfo pegFixDiag;
	assert(parse_tree_diagnostic_at(pegFixTree, 0, &pegFixDiag) == ParseStatus.PARSE_OK, "declarative @fixit diagnostic reads");
	assert(pegFixDiag.has_fix == 1, "declarative @fixit carries quick-fix");
	assert(pegFixDiag.code[0 .. pegFixDiag.code_len] == "C001", "declarative @fixit code matches");
	assert(pegFixDiag.fix_replacement[0 .. pegFixDiag.fix_replacement_len] == "let item = 7", "declarative @fixit splices metavariables verbatim");

	// Named CST child field queries through the C ABI (`parse_compiled_field_id`, `parse_tree_node_field`, `parse_tree_child_by_field`).
	auto fieldGrammar = parse_grammar_create();
	assert(fieldGrammar !is null, "field C grammar creates");
	scope(exit) parse_grammar_destroy(fieldGrammar);
	static immutable string fieldPeg =
		"assign <- target:ident '=' value:num (',' value:num)* !.\n" ~
		"@token\nident <- [a-z]+\n" ~
		"@token\nnum <- [0-9]+\n";
	assert(parse_grammar_load_peg(fieldGrammar, fieldPeg.ptr, fieldPeg.length) == ParseStatus.PARSE_OK, "field PEG loads via C ABI");
	ParseCompiled* fieldCompiled = null;
	assert(parse_grammar_compile(fieldGrammar, &fieldCompiled) == ParseStatus.PARSE_OK, "field grammar compiles via C ABI");
	scope(exit) parse_compiled_destroy(fieldCompiled);

	immutable targetField = parse_compiled_field_id(fieldCompiled, "target".ptr, 6);
	immutable valueField = parse_compiled_field_id(fieldCompiled, "value".ptr, 5);
	assert(targetField != ushort.max, "target field id resolves via C ABI");
	assert(valueField != ushort.max, "value field id resolves via C ABI");
	assert(parse_compiled_field_id(fieldCompiled, "missing".ptr, 7) == ushort.max, "unknown field returns ushort.max");

	ParseTree* fieldTree = null;
	assert(parse_run(fieldCompiled, "foo=10,20".ptr, 9, &fieldTree) == ParseStatus.PARSE_OK, "field input parses via C ABI");
	scope(exit) parse_tree_destroy(fieldTree);
	assert(parse_tree_is_ok(fieldTree) == 1, "field input parses cleanly");
	immutable fieldRoot = parse_tree_root(fieldTree);
	immutable targetEntity = parse_tree_child_by_field(fieldTree, fieldRoot, targetField, 0);
	immutable firstValue = parse_tree_child_by_field(fieldTree, fieldRoot, valueField, 0);
	immutable secondValue = parse_tree_child_by_field(fieldTree, fieldRoot, valueField, 1);
	assert(targetEntity != uint.max, "target field child locates via C ABI");
	assert(firstValue != uint.max, "first value field child locates via C ABI");
	assert(secondValue != uint.max, "second value field child locates via C ABI");
	assert(parse_tree_child_by_field(fieldTree, fieldRoot, valueField, 2) == uint.max, "out-of-range field occurrence returns uint.max");
	assert(parse_tree_node_field(fieldTree, targetEntity) == targetField, "target child carries targetField");
	assert(parse_tree_node_field(fieldTree, secondValue) == valueField, "second value child carries valueField");
	assert(parse_tree_node_field(fieldTree, fieldRoot) == ushort.max, "root has no field");
}
