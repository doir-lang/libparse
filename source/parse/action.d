/// Runtime semantic action dispatch and ECRS tree reduction for `libparse`.
/// Supports named `@action(name)` hooks registered in D or C (zero code generation) as well as verbatim inline `{ ... }` action payloads bound through an external interpreter or JIT compiler hook.
/// Actions write semantic components and relations directly into the shared `ecrs.context.Context` rather than maintaining a separate parser value stack.
module parse.action;

static import ecrs.context;
static import ecrs.registry;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.string;
static import parse.cst;
static import parse.grammar;
static import std.typecons;

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// Execution status returned by an `ActionHandlerFn`.
enum ActionStatus : ubyte {
	ok, /// Action succeeded; continue traversal.
	skipChildren, /// In `topDown` mode, skip descending into the current node's children.
	abort, /// Stop traversal immediately and report failure.
}

/// Tree walk order used by `runBoundActions` and `runActions`.
enum TraversalOrder : ubyte {
	bottomUp, /// Post-order: children are reduced before their parent (yacc-style lowering).
	topDown, /// Pre-order: parent runs before its children.
}

/// Policy for CST nodes affected by parse errors during action execution.
enum ErrorPolicy : ubyte {
	skipErrorLeaves, /// Skip `NodeKind.error` and `NodeKind.missing` leaves while still visiting recovered parents and valid siblings.
	skipErrorSubtrees, /// Skip any node whose `NodeFlag.hasError` bit is set.
	visitAll, /// Invoke matching actions even on error-flagged nodes.
}

/// Category of a binding diagnostic reported by `bindActions`.
enum BindingFailureKind : ubyte {
	missingNamedAction, /// A rule declares `@action(name)` with no registered handler.
	missingInlineRuntime, /// A rule has an inline `{ ... }` block and no inline compiler or handler is registered.
	inlineCompileFailed, /// The registered `InlineCompilerFn` failed to compile an inline `{ ... }` block.
	allocationRefused, /// Memory allocation failed while preparing the bound table.
}

/// Read-only metadata passed to every action callback alongside the mutable ECRS store.
struct ActionContext {
	const(parse.grammar.CompiledGrammar)* grammar = null; /// Compiled grammar owning `ruleId`.
	ecrs.registry.EntityId root = ecrs.registry.invalidEntity; /// Document root entity holding `DocumentSource`.
	ecrs.registry.EntityId entity = ecrs.registry.invalidEntity; /// Current CST node entity being reduced.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Grammar rule id of `entity`.
	const(char)[] text; /// Exact UTF-8 slice of `entity` in `DocumentSource`.
	const(char)[] actionName; /// Rule's `@action(name)` identifier or optional inline dialect tag.
	const(char)[] actionSource; /// Rule's verbatim inline `{ ... }` source payload, if any.
	void* userData = null; /// Opaque caller or compiled-runtime pointer bound to this action.
}

/// Semantic action handler invoked on matched CST entities.
/// Mutates `store` directly (for example attaching AST or evaluation components to `context.entity`).
alias ActionHandlerFn = ActionStatus function(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow;

/// Result returned by an `InlineCompilerFn` when compiling a verbatim inline `{ ... }` action block once at bind time.
struct CompiledInlineAction {
	ActionHandlerFn handler = null; /// Compiled entry trampoline invoked on matching CST nodes.
	void* userData = null; /// Opaque handle to the compiled artifact passed in `ActionContext.userData`.
	bool ok = false; /// True if compilation succeeded.
}

/// External compiler callback invoked once per inline `{ ... }` rule during `bindActions` (for example a JIT compiler).
alias InlineCompilerFn = CompiledInlineAction function(parse.grammar.RuleId ruleId, const(char)[] ruleName, const(char)[] dialectTag, const(char)[] actionSource, void* compilerData) @nogc nothrow;

/// Destructor callback releasing one `CompiledInlineAction.userData` handle when `BoundActions` is freed.
alias InlineReleaseFn = void function(void* compiledData, void* compilerData) @nogc nothrow;

/// Named or rule-keyed handler entry stored in an `ActionRegistry`.
struct ActionEntry {
	fp.string.String key; /// Owned action name or rule name.
	ActionHandlerFn handler = null; /// Action callback.
	void* userData = null; /// Opaque caller pointer passed in `ActionContext.userData`.
}

/// Mutable registry mapping `@action(name)` tags, fallback rule names, and optional inline runtimes to handlers.
/// Release with `scope(exit) free(registry)`.
struct ActionRegistry {
	fp.dynarray.DynamicArray!ActionEntry namedHandlers; /// Handlers matching `@action(name)` annotations.
	fp.dynarray.DynamicArray!ActionEntry ruleHandlers; /// Handlers attached by rule name (useful for unmodified `.peg` grammars).
	ActionHandlerFn inlineHandler = null; /// Optional dynamic handler invoked for `ActionKind.inlineSource` rules when no `inlineCompiler` is set.
	void* inlineHandlerData = null; /// Opaque pointer passed to `inlineHandler`.
	InlineCompilerFn inlineCompiler = null; /// Optional compile-once callback for `ActionKind.inlineSource` rules.
	InlineReleaseFn inlineRelease = null; /// Optional destructor for handles produced by `inlineCompiler`.
	void* inlineCompilerData = null; /// Opaque compiler context passed to `inlineCompiler` and `inlineRelease`.
}

/// One diagnostic recorded when binding an `ActionRegistry` to a `CompiledGrammar`.
struct BindingIssue {
	fp.string.String detail; /// Owned human-readable failure description.
	parse.grammar.RuleId ruleId = parse.grammar.invalidRule; /// Rule that failed to bind.
	BindingFailureKind kind = BindingFailureKind.missingNamedAction; /// Failure category.
}

/// One `RuleId`-indexed slot inside a `BoundActions` dispatch table.
struct BoundActionSlot {
	ActionHandlerFn handler = null; /// Bound callback, or null if this rule has no action.
	void* userData = null; /// Opaque pointer forwarded in `ActionContext.userData`.
	bool ownsInlineData = false; /// True when `userData` came from `inlineCompiler` and must be released by `inlineRelease`.
}

/// O(1) `RuleId`-indexed action dispatch table compiled for one `CompiledGrammar`.
/// Release with `scope(exit) free(bound)`.
struct BoundActions {
	fp.dynarray.DynamicArray!BoundActionSlot slots; /// Dispatch slots indexed by `RuleId`.
	fp.dynarray.DynamicArray!BindingIssue issues; /// Binding issues found across the grammar's rules.
	InlineReleaseFn inlineRelease = null; /// Copied destructor for compiled inline handles.
	void* inlineCompilerData = null; /// Copied compiler context passed to `inlineRelease`.
	bool ok = false; /// True if every action-bearing rule bound cleanly with zero issues.
}

/// Summary of running actions across a parsed ECRS CST.
struct ActionRunResult {
	size_t actionsInvoked = 0; /// Total action callbacks invoked.
	size_t nodesVisited = 0; /// Total CST entities visited.
	ecrs.registry.EntityId abortedEntity = ecrs.registry.invalidEntity; /// Entity that returned `ActionStatus.abort`, if any.
	bool ok = false; /// True if traversal completed without abort or allocation refusal.
}


// --- lifecycle ---------------------------------------------------------------

/// Releases all entries owned by `registry`, leaving it empty.
///
/// Params:
///   registry = Action registry to release.
///
/// Examples:
/// ---
/// ActionRegistry registry;
/// free(registry);
/// assert(fp.dynarray.size(registry.namedHandlers) == 0);
/// ---
void free(ref ActionRegistry registry) @trusted {
	fp.dynarray.free(registry.namedHandlers);
	fp.dynarray.free(registry.ruleHandlers);
	registry = ActionRegistry.init;

	assert(fp.dynarray.size(registry.namedHandlers) == 0, "action registry released");
}

/// Releases all compiled inline handles and tables owned by `bound`, leaving it empty.
///
/// Params:
///   bound = Bound action table to release.
///
/// Examples:
/// ---
/// BoundActions bound;
/// free(bound);
/// assert(!bound.ok);
/// ---
void free(ref BoundActions bound) @trusted {
	if (bound.inlineRelease !is null) {
		foreach (i; 0 .. fp.dynarray.size(bound.slots)) {
			if (bound.slots[i].ownsInlineData)
				bound.inlineRelease(bound.slots[i].userData, bound.inlineCompilerData);
		}
	}
	fp.dynarray.free(bound.slots);
	fp.dynarray.free(bound.issues);
	bound = BoundActions.init;

	assert(fp.dynarray.size(bound.slots) == 0, "bound action table released");
}


// --- registration ------------------------------------------------------------

/// Registers or replaces the handler bound to `@action(actionName)`.
///
/// Params:
///   registry = Target action registry.
///   actionName = Non-empty `@action(...)` name.
///   handler = Non-null callback invoked on matching CST nodes.
///   userData = Optional opaque caller pointer forwarded in `ActionContext.userData`.
///
/// Returns: True on success, or false on allocation refusal (leaving `registry` intact).
///
/// Examples:
/// ---
/// static ActionStatus noop(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	return ActionStatus.ok;
/// }
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// assert(registerAction(registry, "evalAdd", &noop));
/// assert(fp.dynarray.size(registry.namedHandlers) == 1);
/// ---
bool registerAction(ref ActionRegistry registry, const(char)[] actionName, ActionHandlerFn handler, void* userData = null) @trusted {
	assert(actionName.length > 0, "actionName must not be empty");
	assert(handler !is null, "handler must not be null");

	return upsertHandler(registry.namedHandlers, actionName, handler, userData);
}

/// Registers or replaces a fallback handler matched by grammar rule name (for rules without an explicit `@action` annotation).
///
/// Params:
///   registry = Target action registry.
///   ruleName = Non-empty grammar rule name.
///   handler = Non-null callback invoked on matching CST nodes.
///   userData = Optional opaque caller pointer forwarded in `ActionContext.userData`.
///
/// Returns: True on success, or false on allocation refusal (leaving `registry` intact).
///
/// Examples:
/// ---
/// static ActionStatus noop(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	return ActionStatus.ok;
/// }
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// assert(registerRuleAction(registry, "number", &noop));
/// assert(fp.dynarray.size(registry.ruleHandlers) == 1);
/// ---
bool registerRuleAction(ref ActionRegistry registry, const(char)[] ruleName, ActionHandlerFn handler, void* userData = null) @trusted {
	assert(ruleName.length > 0, "ruleName must not be empty");
	assert(handler !is null, "handler must not be null");

	return upsertHandler(registry.ruleHandlers, ruleName, handler, userData);
}

/// Installs an interpreted fallback handler invoked for rules carrying verbatim inline `{ ... }` action blocks.
///
/// Params:
///   registry = Target action registry.
///   handler = Callback receiving `ActionContext.actionSource` (or null to clear).
///   userData = Optional opaque pointer passed to `handler`.
///
/// Examples:
/// ---
/// static ActionStatus evalInline(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	return ActionStatus.ok;
/// }
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// setInlineHandler(registry, &evalInline);
/// assert(registry.inlineHandler !is null);
/// ---
void setInlineHandler(ref ActionRegistry registry, ActionHandlerFn handler, void* userData = null) {
	registry.inlineHandler = handler;
	registry.inlineHandlerData = userData;
}

/// Installs a compile-once compiler callback for inline `{ ... }` action blocks (invoked during `bindActions`).
///
/// Params:
///   registry = Target action registry.
///   compiler = Compiler callback producing a `CompiledInlineAction` per inline rule (or null to clear).
///   release = Optional destructor releasing compiled `userData` handles when `BoundActions` is freed.
///   compilerData = Optional opaque compiler context forwarded to `compiler` and `release`.
///
/// Examples:
/// ---
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// setInlineCompiler(registry, null);
/// assert(registry.inlineCompiler is null);
/// ---
void setInlineCompiler(ref ActionRegistry registry, InlineCompilerFn compiler, InlineReleaseFn release = null, void* compilerData = null) {
	registry.inlineCompiler = compiler;
	registry.inlineRelease = release;
	registry.inlineCompilerData = compilerData;
}


// --- binding and execution ---------------------------------------------------

/// Resolves all rule actions in `grammar` against `registry`, producing an O(1) `RuleId`-indexed `BoundActions` table.
/// Reports unbound `@action(name)` annotations and inline compilation failures in `BoundActions.issues`.
///
/// Params:
///   registry = Registered named, rule-name, and inline action handlers.
///   grammar = Compiled grammar whose rules are being bound.
///
/// Returns: Owned `BoundActions`; release with `scope(exit) free(bound)`.
///
/// Examples:
/// ---
/// static import parse.peg;
/// static ActionStatus noop(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	return ActionStatus.ok;
/// }
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "@action(hit)\nprog <- 'ok' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// assert(registerAction(registry, "hit", &noop));
/// auto bound = bindActions(registry, compiled);
/// scope(exit) free(bound);
/// assert(bound.ok);
/// ---
BoundActions bindActions(ref const ActionRegistry registry, ref const parse.grammar.CompiledGrammar grammar) @trusted {
	BoundActions bound;
	bound.inlineRelease = registry.inlineRelease;
	bound.inlineCompilerData = cast(void*) registry.inlineCompilerData;
	immutable ruleCount = fp.dynarray.size(grammar.rules);
	if (!fp.dynarray.reserve(bound.slots, ruleCount)) {
		cast(void) recordIssue(bound, parse.grammar.invalidRule, BindingFailureKind.allocationRefused, "allocation refused while sizing action table");
		return bound;
	}
	foreach (i; 0 .. ruleCount) {
		BoundActionSlot slot;
		bindRuleSlot(registry, grammar.rules[i], cast(parse.grammar.RuleId) i, slot, bound);
		if (!fp.dynarray.pushBack(bound.slots, slot)) {
			if (slot.ownsInlineData && bound.inlineRelease !is null)
				bound.inlineRelease(slot.userData, bound.inlineCompilerData);
			cast(void) recordIssue(bound, cast(parse.grammar.RuleId) i, BindingFailureKind.allocationRefused, "allocation refused while storing bound action slot");
			return bound;
		}
	}
	bound.ok = fp.dynarray.size(bound.issues) == 0;
	assert(validateInvariants(bound), "bound action table satisfies invariants");
	return bound;
}

/// Walks the ECRS CST rooted at `startEntity` (defaulting to `root`) and invokes every bound action on `store`.
///
/// Params:
///   bound = Compiled `RuleId`-indexed action table from `bindActions`.
///   grammar = Compiled grammar matching `bound`.
///   store = Mutable ECRS store holding the CST and receiving action-written components.
///   root = Document root entity owning `DocumentSource`.
///   order = Traversal order (`bottomUp` post-order by default, or `topDown` pre-order).
///   errorPolicy = How error/missing CST nodes are handled during traversal.
///   startEntity = Optional subtree root to walk (for incremental updates); defaults to `root`.
///
/// Returns: `ActionRunResult` summarizing invoked actions and completion status.
///
/// Examples:
/// ---
/// static import parse.peg;
/// static import parse.vm;
/// static ActionStatus countRule(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	auto counter = cast(size_t*) context.userData;
/// 	(*counter)++;
/// 	return ActionStatus.ok;
/// }
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "prog <- item+ !.\n@action(count)\nitem <- 'a'\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "aaa");
/// scope(exit) parse.vm.free(parsed);
/// size_t hits = 0;
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// assert(registerAction(registry, "count", &countRule, &hits));
/// auto bound = bindActions(registry, compiled);
/// scope(exit) free(bound);
/// immutable run = runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root);
/// assert(run.ok);
/// assert(hits == 3);
/// ---
ActionRunResult runBoundActions(ref const BoundActions bound, ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, ecrs.registry.EntityId root, TraversalOrder order = TraversalOrder.bottomUp, ErrorPolicy errorPolicy = ErrorPolicy.skipErrorLeaves, ecrs.registry.EntityId startEntity = ecrs.registry.invalidEntity) @trusted {
	assert(validateInvariants(bound), "bound actions satisfy invariants");

	ActionRunResult result;
	immutable entry = startEntity == ecrs.registry.invalidEntity ? root : startEntity;
	if (root == ecrs.registry.invalidEntity || entry == ecrs.registry.invalidEntity) {
		result.ok = true;
		return result;
	}

	struct VisitFrame {
		ecrs.registry.EntityId entity;
		bool expanded;
	}
	fp.dynarray.DynamicArray!VisitFrame worklist;
	scope(exit) fp.dynarray.free(worklist);
	if (!fp.dynarray.pushBack(worklist, VisitFrame(entry, false))) return result;

	while (fp.dynarray.size(worklist) > 0) {
		immutable frame = *fp.dynarray.back(worklist);
		cast(void) fp.dynarray.removeLast(worklist);
		immutable node = parse.cst.syntaxNodeOf(store, frame.entity);
		if (shouldSkipNode(node, errorPolicy)) continue;

		if (order == TraversalOrder.bottomUp && !frame.expanded) {
			const kids = parse.cst.childrenOf(store, frame.entity);
			if (kids.length > 0) {
				if (!fp.dynarray.pushBack(worklist, VisitFrame(frame.entity, true))) return result;
				foreach_reverse (child; kids)
					if (!fp.dynarray.pushBack(worklist, VisitFrame(child, false))) return result;
				continue;
			}
		}

		result.nodesVisited++;
		immutable status = invokeSlot(bound, grammar, store, root, frame.entity, node.ruleId, result);
		if (status == ActionStatus.abort) {
			result.abortedEntity = frame.entity;
			return result;
		}
		if (order == TraversalOrder.topDown && status != ActionStatus.skipChildren) {
			const kids = parse.cst.childrenOf(store, frame.entity);
			foreach_reverse (child; kids)
				if (!fp.dynarray.pushBack(worklist, VisitFrame(child, false))) return result;
		}
	}
	result.ok = true;
	return result;
}

/// Convenience one-shot helper that binds `registry` to `grammar`, runs actions across `root`, and releases the temporary `BoundActions`.
/// Fails cleanly (`ok == false`) if any action-bearing rule fails to bind.
///
/// Params:
///   registry = Action registry containing handlers.
///   grammar = Compiled grammar matching the parsed CST.
///   store = Mutable ECRS store holding the CST.
///   root = Document root entity.
///   order = Traversal order (`bottomUp` by default).
///   errorPolicy = Policy for error-flagged nodes.
///
/// Returns: `ActionRunResult` summarizing invoked actions and completion status.
///
/// Examples:
/// ---
/// static import parse.peg;
/// static import parse.vm;
/// static ActionStatus mark(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
/// 	auto hits = cast(size_t*) context.userData;
/// 	(*hits)++;
/// 	return ActionStatus.ok;
/// }
/// parse.grammar.Grammar grammar;
/// scope(exit) parse.grammar.free(grammar);
/// auto loaded = parse.peg.parsePegInto(grammar, "@action(mark)\nprog <- 'x' !.\n");
/// scope(exit) parse.peg.free(loaded);
/// auto compiled = parse.grammar.compileGrammar(grammar);
/// scope(exit) parse.grammar.free(compiled);
/// auto parsed = parse.vm.parseDocument(compiled, "x");
/// scope(exit) parse.vm.free(parsed);
/// size_t hits = 0;
/// ActionRegistry registry;
/// scope(exit) free(registry);
/// assert(registerAction(registry, "mark", &mark, &hits));
/// immutable run = runActions(registry, compiled, parsed.tree.store, parsed.tree.root);
/// assert(run.ok);
/// assert(hits == 1);
/// ---
ActionRunResult runActions(ref const ActionRegistry registry, ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, ecrs.registry.EntityId root, TraversalOrder order = TraversalOrder.bottomUp, ErrorPolicy errorPolicy = ErrorPolicy.skipErrorLeaves) @trusted {
	auto bound = bindActions(registry, grammar);
	scope(exit) free(bound);
	if (!bound.ok) return ActionRunResult.init;
	return runBoundActions(bound, grammar, store, root, order, errorPolicy);
}

/// Checks structural invariants of a `BoundActions` table.
///
/// Params:
///   bound = Bound action table to validate.
///
/// Returns: True if all invariants hold.
///
/// Examples:
/// ---
/// BoundActions empty;
/// assert(validateInvariants(empty));
/// ---
bool validateInvariants(ref const BoundActions bound) @trusted {
	if (bound.ok && fp.dynarray.size(bound.issues) > 0) return false;
	foreach (i; 0 .. fp.dynarray.size(bound.slots)) {
		if (bound.slots[i].ownsInlineData && bound.slots[i].handler is null) return false;
	}
	return true;
}


// --- helpers -----------------------------------------------------------------

private bool upsertHandler(ref fp.dynarray.DynamicArray!ActionEntry table, const(char)[] key, ActionHandlerFn handler, void* userData) @trusted {
	foreach (i; 0 .. fp.dynarray.size(table)) {
		if (fp.string.equal(table[i].key, key)) {
			table[i].handler = handler;
			table[i].userData = userData;
			return true;
		}
	}
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(key);
	if (copied.isNull) return false;
	ActionEntry entry;
	entry.key = copied.get;
	entry.handler = handler;
	entry.userData = userData;
	return fp.dynarray.pushBack(table, entry);
}

private const(ActionEntry)* findEntry(ref const fp.dynarray.DynamicArray!ActionEntry table, const(char)[] key) @trusted {
	foreach (i; 0 .. fp.dynarray.size(table)) {
		if (fp.string.equal(table[i].key, key)) return &table[i];
	}
	return null;
}

private bool recordIssue(ref BoundActions bound, parse.grammar.RuleId ruleId, BindingFailureKind kind, const(char)[] text) @trusted {
	std.typecons.Nullable!(fp.string.String) copied;
	copied = fp.string.clone(text);
	if (copied.isNull) return false;
	BindingIssue issue;
	issue.detail = copied.get;
	issue.ruleId = ruleId;
	issue.kind = kind;
	return fp.dynarray.pushBack(bound.issues, issue);
}

private void bindRuleSlot(ref const ActionRegistry registry, ref const parse.grammar.CompiledRule rule, parse.grammar.RuleId ruleId, ref BoundActionSlot slot, ref BoundActions bound) @trusted {
	final switch (rule.actionKind) {
		case parse.grammar.ActionKind.none:
			const byRule = findEntry(registry.ruleHandlers, fp.string.slice(rule.name));
			if (byRule !is null) {
				slot.handler = byRule.handler;
				slot.userData = cast(void*) byRule.userData;
			}
			return;
		case parse.grammar.ActionKind.named:
			const byName = findEntry(registry.namedHandlers, fp.string.slice(rule.actionName));
			if (byName !is null) {
				slot.handler = byName.handler;
				slot.userData = cast(void*) byName.userData;
				return;
			}
			cast(void) recordIssue(bound, ruleId, BindingFailureKind.missingNamedAction, fp.string.slice(rule.actionName));
			return;
		case parse.grammar.ActionKind.inlineSource:
			bindInlineRuleSlot(registry, rule, ruleId, slot, bound);
			return;
	}
}

private void bindInlineRuleSlot(ref const ActionRegistry registry, ref const parse.grammar.CompiledRule rule, parse.grammar.RuleId ruleId, ref BoundActionSlot slot, ref BoundActions bound) @trusted {
	if (registry.inlineCompiler !is null) {
		auto compiled = registry.inlineCompiler(ruleId, fp.string.slice(rule.name), fp.string.slice(rule.actionName), fp.string.slice(rule.actionSource), cast(void*) registry.inlineCompilerData);
		if (compiled.ok && compiled.handler !is null) {
			slot.handler = compiled.handler;
			slot.userData = compiled.userData;
			slot.ownsInlineData = true;
			return;
		}
		cast(void) recordIssue(bound, ruleId, BindingFailureKind.inlineCompileFailed, fp.string.slice(rule.name));
		return;
	}
	if (registry.inlineHandler !is null) {
		slot.handler = registry.inlineHandler;
		slot.userData = cast(void*) registry.inlineHandlerData;
		return;
	}
	const byRule = findEntry(registry.ruleHandlers, fp.string.slice(rule.name));
	if (byRule !is null) {
		slot.handler = byRule.handler;
		slot.userData = cast(void*) byRule.userData;
		return;
	}
	cast(void) recordIssue(bound, ruleId, BindingFailureKind.missingInlineRuntime, fp.string.slice(rule.name));
}

private bool shouldSkipNode(parse.cst.SyntaxNode node, ErrorPolicy policy) {
	if (policy == ErrorPolicy.visitAll) return false;
	if (policy == ErrorPolicy.skipErrorSubtrees) return (node.flags & parse.cst.NodeFlag.hasError) != 0;
	return node.kind == parse.cst.NodeKind.error || node.kind == parse.cst.NodeKind.missing;
}

private ActionStatus invokeSlot(ref const BoundActions bound, ref const parse.grammar.CompiledGrammar grammar, ref ecrs.context.Context store, ecrs.registry.EntityId root, ecrs.registry.EntityId entity, parse.grammar.RuleId ruleId, ref ActionRunResult result) @trusted {
	if (ruleId >= fp.dynarray.size(bound.slots)) return ActionStatus.ok;
	const slot = &bound.slots[ruleId];
	if (slot.handler is null) return ActionStatus.ok;

	ActionContext context;
	context.grammar = &grammar;
	context.root = root;
	context.entity = entity;
	context.ruleId = ruleId;
	context.text = parse.cst.textOf(store, root, entity);
	if (ruleId < fp.dynarray.size(grammar.rules)) {
		context.actionName = fp.string.slice(grammar.rules[ruleId].actionName);
		context.actionSource = fp.string.slice(grammar.rules[ruleId].actionSource);
	}
	context.userData = cast(void*) slot.userData;
	result.actionsInvoked++;
	return slot.handler(store, context);
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import fp.pointer;
	static import fp.testing;
	static import parse.peg;
	static import parse.vm;
}

@system unittest {
	// Option 1 end-to-end: `@action(name)` bottom-up calculator storing evaluated values directly in the ECRS Context.
	struct CalcValue {
		long value = 0;
	}

	static ActionStatus evalNumber(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		long parsed = 0;
		foreach (byteValue; context.text)
			parsed = parsed * 10 + (byteValue - '0');
		return ecrs.context.setComponent!CalcValue(store, context.entity, CalcValue(parsed)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus evalSum(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		long total = 0;
		foreach (child; parse.cst.childrenOf(store, context.entity)) {
			const childValue = ecrs.context.findComponent!CalcValue(store, child);
			if (childValue !is null) total += childValue.value;
		}
		return ecrs.context.setComponent!CalcValue(store, context.entity, CalcValue(total)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus evalProduct(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		long product = 1;
		foreach (child; parse.cst.childrenOf(store, context.entity)) {
			const childValue = ecrs.context.findComponent!CalcValue(store, child);
			if (childValue !is null) product *= childValue.value;
		}
		return ecrs.context.setComponent!CalcValue(store, context.entity, CalcValue(product)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static immutable string calcPeg =
		"@action(calc.sum)\nexpr <- term ('+' term)* !.\n" ~
		"@action(calc.product)\nterm <- number ('*' number)*\n" ~
		"@token\n@semantic(number)\n@action(calc.number)\nnumber <- [0-9]+\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, calcPeg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "calculator grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "calculator grammar compiles");

	auto parsed = parse.vm.parseDocument(compiled, "2+3*4+5");
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "expression parses cleanly");

	ActionRegistry registry;
	scope(exit) free(registry);
	assert(registerAction(registry, "calc.number", &evalNumber), "register number action");
	assert(registerAction(registry, "calc.product", &evalProduct), "register product action");
	assert(registerAction(registry, "calc.sum", &evalSum), "register sum action");

	immutable run = runActions(registry, compiled, parsed.tree.store, parsed.tree.root);
	assert(run.ok, "bottom-up calculator actions succeed");
	assert(run.actionsInvoked == 8, "4 numbers + 3 terms + 1 expr evaluated");
	const rootValue = ecrs.context.findComponent!CalcValue(parsed.tree.store, parsed.tree.root);
	assert(rootValue !is null, "root entity carries evaluated CalcValue in ECRS");
	assert(rootValue.value == 19, "2 + 3 * 4 + 5 evaluates to 19");
}

@system unittest {
	// Option 3 seam: compile-once inline `{ ... }` action compiler with handle cleanup, interpreted fallback, and unbound action reporting.
	struct CompiledHandle {
		long multiplier = 1;
	}
	struct CompilerStats {
		size_t compiledCount = 0;
		size_t releasedCount = 0;
		long sum = 0;
	}
	struct MiniResult {
		long value = 0;
	}

	static ActionStatus runCompiledInline(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		const handle = cast(const(CompiledHandle)*) context.userData;
		long value = 0;
		foreach (byteValue; context.text)
			if (byteValue >= '0' && byteValue <= '9') value = value * 10 + (byteValue - '0');
		return ecrs.context.setComponent!MiniResult(store, context.entity, MiniResult(value * handle.multiplier)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static CompiledInlineAction compileInline(parse.grammar.RuleId ruleId, const(char)[] ruleName, const(char)[] dialectTag, const(char)[] actionSource, void* compilerData) @nogc nothrow {
		assert(ruleId != parse.grammar.invalidRule, "inline compiler receives valid ruleId");
		assert(ruleName == "num" || ruleName == "bad", "inline compiler receives rule name");
		auto stats = cast(CompilerStats*) compilerData;
		if (fp.string.contains(actionSource, "FAIL", 0)) return CompiledInlineAction.init;
		assert(dialectTag == "doir", "inline compiler receives @action dialect tag");
		auto handle = fp.pointer.allocate!CompiledHandle(1);
		if (handle is null) return CompiledInlineAction.init;
		handle.multiplier = fp.string.contains(actionSource, "*10", 0) ? 10 : 1;
		stats.compiledCount++;
		return CompiledInlineAction(&runCompiledInline, handle, true);
	}

	static void releaseInline(void* compiledData, void* compilerData) @nogc nothrow {
		auto stats = cast(CompilerStats*) compilerData;
		stats.releasedCount++;
		fp.pointer.free(cast(CompiledHandle*) compiledData);
	}

	static ActionStatus interpretInline(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		auto stats = cast(CompilerStats*) context.userData;
		if (fp.string.contains(context.actionSource, "*10", 0)) stats.sum += 10;
		return ActionStatus.ok;
	}

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, "prog <- num !.\n@token\n@action(doir)\nnum <- [0-9]+ { value *10 }\n");
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "inline action grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "inline action grammar compiles");

	auto parsed = parse.vm.parseDocument(compiled, "7");
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "input parses cleanly");

	// Missing inline runtime reports clean BindingFailureKind.missingInlineRuntime.
	ActionRegistry emptyRegistry;
	scope(exit) free(emptyRegistry);
	auto missingBound = bindActions(emptyRegistry, compiled);
	scope(exit) free(missingBound);
	assert(!missingBound.ok, "missing inline runtime fails bind");
	assert(fp.dynarray.size(missingBound.issues) == 1, "one binding issue recorded");
	assert(missingBound.issues[0].kind == BindingFailureKind.missingInlineRuntime, "issue kind is missingInlineRuntime");

	// Interpreted fallback works without a compiler.
	CompilerStats stats;
	ActionRegistry interpRegistry;
	scope(exit) free(interpRegistry);
	setInlineHandler(interpRegistry, &interpretInline, &stats);
	immutable interpRun = runActions(interpRegistry, compiled, parsed.tree.store, parsed.tree.root);
	assert(interpRun.ok, "interpreted inline handler runs cleanly");
	assert(stats.sum == 10, "interpreted handler saw verbatim inline actionSource");

	// Compile-once compiler compiles once and releases handle cleanly on `free(bound)`.
	ActionRegistry jitRegistry;
	scope(exit) free(jitRegistry);
	setInlineCompiler(jitRegistry, &compileInline, &releaseInline, &stats);
	{
		auto jitBound = bindActions(jitRegistry, compiled);
		scope(exit) free(jitBound);
		assert(jitBound.ok, "inline compiler binds cleanly");
		assert(stats.compiledCount == 1, "inline block compiled once");
		immutable jitRun = runBoundActions(jitBound, compiled, parsed.tree.store, parsed.tree.root);
		assert(jitRun.ok, "compiled inline action runs cleanly");
		const kids = parse.cst.childrenOf(parsed.tree.store, parsed.tree.root);
		const reduced = ecrs.context.findComponent!MiniResult(parsed.tree.store, kids[0]);
		assert(reduced !is null, "compiled inline action wrote ECRS component");
		assert(reduced.value == 70, "7 * 10 == 70 from compiled inline handle");
	}
	assert(stats.releasedCount == 1, "free(bound) released compiled inline handle");

	// Missing named action and inline compile failure report distinct binding issue kinds.
	parse.grammar.Grammar badGrammar;
	scope(exit) parse.grammar.free(badGrammar);
	auto badLoaded = parse.peg.parsePegInto(badGrammar, "@action(unregistered)\nprog <- bad\nbad <- 'x' { FAIL }\n");
	scope(exit) parse.peg.free(badLoaded);
	assert(badLoaded.ok, "bad-action test grammar loads");
	auto badCompiled = parse.grammar.compileGrammar(badGrammar);
	scope(exit) parse.grammar.free(badCompiled);
	assert(badCompiled.ok, "bad-action test grammar compiles");
	auto badBound = bindActions(jitRegistry, badCompiled);
	scope(exit) free(badBound);
	assert(!badBound.ok, "unbound named action and failing inline compiler fail bind");
	assert(fp.dynarray.size(badBound.issues) == 2, "both binding issues reported");
	assert(badBound.issues[0].kind == BindingFailureKind.missingNamedAction, "first issue is missingNamedAction");
	assert(badBound.issues[1].kind == BindingFailureKind.inlineCompileFailed, "second issue is inlineCompileFailed");
}

@system unittest {
	// Top-down `skipChildren`, `abort`, rule-name overrides, subtree execution, and allocation-refusal safety.
	struct TraceState {
		size_t visited = 0;
		bool shouldAbort = false;
	}

	static ActionStatus skipBlock(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		auto state = cast(TraceState*) context.userData;
		state.visited++;
		return state.shouldAbort ? ActionStatus.abort : ActionStatus.skipChildren;
	}

	static ActionStatus countLeaf(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		auto state = cast(TraceState*) context.userData;
		state.visited++;
		return ActionStatus.ok;
	}

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, "prog <- block !.\n@braces\nblock <- '{' leaf '}'\n@token\nleaf <- 'x'\n");
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "grammar loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "grammar compiles");

	auto parsed = parse.vm.parseDocument(compiled, "{x}");
	scope(exit) parse.vm.free(parsed);
	assert(parsed.ok, "document parses");

	TraceState state;
	ActionRegistry registry;
	scope(exit) free(registry);
	assert(registerRuleAction(registry, "block", &skipBlock, &state), "register rule override for block");
	assert(registerRuleAction(registry, "leaf", &countLeaf, &state), "register rule override for leaf");
	auto bound = bindActions(registry, compiled);
	scope(exit) free(bound);
	assert(bound.ok, "rule-name overrides bind cleanly");

	// Top-down skipChildren prevents visiting `leaf`.
	immutable skipped = runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root, TraversalOrder.topDown);
	assert(skipped.ok, "top-down run succeeds");
	assert(state.visited == 1, "skipChildren skipped descending into leaf");

	// Running directly on the `leaf` subtree still visits `leaf`.
	const blockEntity = parse.cst.childrenOf(parsed.tree.store, parsed.tree.root)[0];
	const blockKids = parse.cst.childrenOf(parsed.tree.store, blockEntity);
	ecrs.registry.EntityId leafEntity = ecrs.registry.invalidEntity;
	foreach (child; blockKids) {
		if (parse.cst.syntaxNodeOf(parsed.tree.store, child).ruleId == parse.grammar.findCompiledRule(compiled, "leaf"))
			leafEntity = child;
	}
	assert(leafEntity != ecrs.registry.invalidEntity, "located leaf entity");
	immutable subRun = runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root, TraversalOrder.bottomUp, ErrorPolicy.skipErrorLeaves, leafEntity);
	assert(subRun.ok, "subtree run succeeds");
	assert(state.visited == 2, "subtree run invoked leaf action only");

	// Abort propagates cleanly with `abortedEntity`.
	state.shouldAbort = true;
	immutable aborted = runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root, TraversalOrder.topDown);
	assert(!aborted.ok, "abort stops traversal");
	assert(aborted.abortedEntity == blockEntity, "abortedEntity identifies the aborting node");

	// Allocation-refusal safety on registerAction and bindActions.
	foreach (budget; 0 .. 4) {
		ActionRegistry limited;
		scope(exit) free(limited);
		immutable previous = fp.testing.limitAllocations(budget);
		cast(void) registerAction(limited, "alpha", &countLeaf, &state);
		auto partial = bindActions(limited, compiled);
		fp.testing.restoreAllocator(previous);
		free(partial);
	}
}

@system unittest {
	// End-to-end `@pratt` + `@extend` + `@action(name)` calculator evaluating real precedence and associativity directly in ECRS!
	struct PrattValue {
		long value = 0;
	}
	struct OperandPair {
		long left = 0;
		long right = 0;
		bool ok = false;
	}

	static OperandPair extractPair(ref const ecrs.context.Context store, ecrs.registry.EntityId entity) @nogc nothrow {
		OperandPair pair;
		size_t found = 0;
		foreach (child; parse.cst.childrenOf(store, entity)) {
			const stored = ecrs.context.findComponent!PrattValue(store, child);
			if (stored is null) continue;
			if (found == 0) pair.left = stored.value;
			else if (found == 1) pair.right = stored.value;
			found++;
		}
		pair.ok = found == 2;
		return pair;
	}

	static ActionStatus evalNumber(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		long parsed = 0;
		foreach (byteValue; context.text)
			parsed = parsed * 10 + (byteValue - '0');
		return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(parsed)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus forwardSingle(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		foreach (child; parse.cst.childrenOf(store, context.entity)) {
			const stored = ecrs.context.findComponent!PrattValue(store, child);
			if (stored !is null)
				return ecrs.context.setComponent!PrattValue(store, context.entity, *stored) ? ActionStatus.ok : ActionStatus.abort;
		}
		return ActionStatus.abort;
	}

	static ActionStatus evalNeg(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		foreach (child; parse.cst.childrenOf(store, context.entity)) {
			const stored = ecrs.context.findComponent!PrattValue(store, child);
			if (stored !is null)
				return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(-stored.value)) ? ActionStatus.ok : ActionStatus.abort;
		}
		return ActionStatus.abort;
	}

	static ActionStatus evalPow(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		immutable pair = extractPair(store, context.entity);
		if (!pair.ok) return ActionStatus.abort;
		long power = 1;
		foreach (i; 0 .. pair.right) power *= pair.left;
		return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(power)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus evalMul(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		immutable pair = extractPair(store, context.entity);
		if (!pair.ok) return ActionStatus.abort;
		return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(pair.left * pair.right)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus evalAdd(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		immutable pair = extractPair(store, context.entity);
		if (!pair.ok) return ActionStatus.abort;
		return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(pair.left + pair.right)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static ActionStatus evalSub(ref ecrs.context.Context store, ref const ActionContext context) @nogc nothrow {
		immutable pair = extractPair(store, context.entity);
		if (!pair.ok) return ActionStatus.abort;
		return ecrs.context.setComponent!PrattValue(store, context.entity, PrattValue(pair.left - pair.right)) ? ActionStatus.ok : ActionStatus.abort;
	}

	static immutable string prattCalcPeg =
		"@action(pass)\nprog <- ws expr ws !.\n" ~
		"@pratt\n@action(pass)\nexpr <- primary\n" ~
		"  -- power:\n" ~
		"  @action(pow)\n  | right pow <- '^'\n" ~
		"  -- unary:\n" ~
		"  @action(neg)\n  | prefix neg <- '-'\n" ~
		"  -- multiplicative:\n" ~
		"  @action(mul)\n  | left mul <- '*'\n" ~
		"  -- additive:\n" ~
		"  @action(add)\n  | left add <- '+'\n" ~
		"  @action(sub)\n  | left sub <- '-'\n" ~
		"@action(pass)\nprimary <- '(' ws expr ws ')' / num\n" ~
		"@token\n@action(num)\nnum <- [0-9]+\n" ~
		"@trivia\nws <- [ \\t]*\n";

	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	auto loaded = parse.peg.parsePegInto(grammar, prattCalcPeg);
	scope(exit) parse.peg.free(loaded);
	assert(loaded.ok, "Pratt calculator PEG loads");
	auto compiled = parse.grammar.compileGrammar(grammar);
	scope(exit) parse.grammar.free(compiled);
	assert(compiled.ok, "Pratt calculator PEG compiles");

	ActionRegistry registry;
	scope(exit) free(registry);
	assert(registerAction(registry, "pass", &forwardSingle), "register pass");
	assert(registerAction(registry, "num", &evalNumber), "register num");
	assert(registerAction(registry, "neg", &evalNeg), "register neg");
	assert(registerAction(registry, "pow", &evalPow), "register pow");
	assert(registerAction(registry, "mul", &evalMul), "register mul");
	assert(registerAction(registry, "add", &evalAdd), "register add");
	assert(registerAction(registry, "sub", &evalSub), "register sub");
	auto bound = bindActions(registry, compiled);
	scope(exit) free(bound);
	assert(bound.ok, "all Pratt arm @action handlers bind cleanly");

	static struct EvalCase {
		string input;
		long expected;
	}
	static immutable EvalCase[6] cases = [
		EvalCase("2 + 3 * 4 ^ 2", 50),
		EvalCase("2 ^ 3 ^ 2", 512),
		EvalCase("10 - 3 - 2", 5),
		EvalCase("-2 ^ 3", -8),
		EvalCase("-2 * 3", -6),
		EvalCase("(2 + 3) * (4 - 1)", 15),
	];
	foreach (entry; cases) {
		auto parsed = parse.vm.parseDocument(compiled, entry.input);
		scope(exit) parse.vm.free(parsed);
		assert(parsed.ok, "Pratt calculator input parses");
		immutable run = runBoundActions(bound, compiled, parsed.tree.store, parsed.tree.root);
		assert(run.ok, "Pratt calculator actions succeed");
		const resultValue = ecrs.context.findComponent!PrattValue(parsed.tree.store, parsed.tree.root);
		assert(resultValue !is null, "root carries evaluated PrattValue");
		assert(resultValue.value == entry.expected, "Pratt precedence and associativity evaluate to expected result");
	}
}
