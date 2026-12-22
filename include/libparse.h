/*
 * libparse C99 Embedding ABI (`libparse`).
 *
 * Exposes an opaque-handle interface for loading PEG grammars, registering
 * example-based `bad` -> `good` fix-its with build-time self-verification,
 * parsing UTF-8 text into an ECRS-backed lossless CST, incremental block
 * reparsing, CST traversal, and Ariadne-style `libdiagnose` rendering.
 */
#ifndef LIBPARSE_H
#define LIBPARSE_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) || defined(__CYGWIN__)
#  if defined(LIBPARSE_BUILD_SHARED)
#    define PARSE_API __declspec(dllexport)
#  elif defined(LIBPARSE_USE_SHARED)
#    define PARSE_API __declspec(dllimport)
#  else
#    define PARSE_API
#  endif
#elif defined(__GNUC__) && __GNUC__ >= 4
#  define PARSE_API __attribute__((visibility("default")))
#else
#  define PARSE_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct parse_grammar parse_grammar_t;
typedef struct parse_compiled parse_compiled_t;
typedef struct parse_tree parse_tree_t;
typedef struct parse_actions parse_actions_t;

typedef enum parse_status {
	PARSE_OK = 0,
	PARSE_ERR_INVALID_ARG = 1,
	PARSE_ERR_GRAMMAR = 2,
	PARSE_ERR_VERIFY = 3,
	PARSE_ERR_NOT_FOUND = 4,
	PARSE_ERR_OOM = 5,
	PARSE_ERR_ACTION = 6
} parse_status_t;

typedef enum parse_action_kind {
	PARSE_ACTION_NONE = 0,
	PARSE_ACTION_NAMED = 1,
	PARSE_ACTION_INLINE = 2
} parse_action_kind_t;

typedef enum parse_action_status {
	PARSE_ACTION_OK = 0,
	PARSE_ACTION_SKIP_CHILDREN = 1,
	PARSE_ACTION_ABORT = 2
} parse_action_status_t;

typedef struct parse_rule_action_info {
	uint32_t rule_id;
	uint8_t action_kind;
	const char* action_name;
	size_t action_name_len;
	const char* action_source;
	size_t action_source_len;
} parse_rule_action_info_t;

typedef struct parse_action_context {
	void* ecrs_context;
	uint32_t root_id;
	uint32_t entity_id;
	uint32_t rule_id;
	const char* text;
	size_t text_len;
	const char* action_name;
	size_t action_name_len;
	const char* action_source;
	size_t action_source_len;
	void* user_data;
} parse_action_context_t;

typedef int (*parse_action_fn)(const parse_action_context_t* context);

typedef enum parse_node_kind {
	PARSE_NODE_RULE = 0,
	PARSE_NODE_TOKEN = 1,
	PARSE_NODE_TRIVIA = 2,
	PARSE_NODE_ERROR = 3,
	PARSE_NODE_MISSING = 4
} parse_node_kind_t;

typedef struct parse_node_info {
	uint32_t entity_id;
	uint32_t parent_id;
	uint32_t rule_id;
	uint32_t child_count;
	size_t start_byte;
	size_t end_byte;
	uint16_t token_kind; /* UINT16_MAX for none, UINT16_MAX - 1 for a backtick keyword. */
	uint8_t node_kind;
	uint8_t flags;
} parse_node_info_t;

typedef struct parse_diagnostic_info {
	size_t start_byte;
	size_t end_byte;
	const char* code;
	size_t code_len;
	const char* message;
	size_t message_len;
	const char* fix_title;
	size_t fix_title_len;
	const char* fix_replacement;
	size_t fix_replacement_len;
	size_t fix_start_byte;
	size_t fix_end_byte;
	uint8_t severity;
	uint8_t has_fix;
} parse_diagnostic_info_t;

typedef struct parse_incremental_stats {
	size_t reused_nodes;
	size_t reparsed_nodes;
	size_t reparsed_bytes;
	size_t total_bytes;
	uint8_t fell_back_to_full;
} parse_incremental_stats_t;

PARSE_API parse_grammar_t* parse_grammar_create(void);
PARSE_API void parse_grammar_destroy(parse_grammar_t* grammar);

PARSE_API int parse_grammar_load_peg(parse_grammar_t* grammar, const char* peg_source, size_t peg_len);
PARSE_API int parse_grammar_set_start(parse_grammar_t* grammar, const char* rule_name, size_t rule_name_len);
PARSE_API int parse_grammar_set_rule_metadata(
	parse_grammar_t* grammar,
	const char* rule_name,
	size_t rule_name_len,
	uint8_t role,
	uint8_t semantic_kind,
	uint8_t delimiter_kind,
	uint8_t top_level);

PARSE_API int parse_grammar_set_rule_action(
	parse_grammar_t* grammar,
	const char* rule_name,
	size_t rule_name_len,
	const char* action_name,
	size_t action_name_len);

PARSE_API int parse_grammar_add_fixit(
	parse_grammar_t* grammar,
	const char* code,
	const char* message,
	const char* fix_title,
	const char* bad_template,
	const char* good_template,
	size_t* out_index);

PARSE_API int parse_grammar_add_fixit_sample(
	parse_grammar_t* grammar,
	size_t example_index,
	const char* var_name,
	const char* sample_text);

PARSE_API int parse_grammar_compile(const parse_grammar_t* grammar, parse_compiled_t** out_compiled);
PARSE_API void parse_compiled_destroy(parse_compiled_t* compiled);
PARSE_API size_t parse_compiled_warning_count(const parse_compiled_t* compiled);
PARSE_API int parse_compiled_verify_fixits(const parse_compiled_t* compiled);
PARSE_API int parse_compiled_rule_action(
	const parse_compiled_t* compiled,
	uint32_t rule_id,
	parse_rule_action_info_t* out_info);
PARSE_API uint16_t parse_compiled_field_id(
	const parse_compiled_t* compiled,
	const char* field_name,
	size_t field_name_len);

PARSE_API parse_actions_t* parse_actions_create(void);
PARSE_API void parse_actions_destroy(parse_actions_t* actions);
PARSE_API int parse_actions_register(
	parse_actions_t* actions,
	const char* action_name,
	size_t action_name_len,
	parse_action_fn callback,
	void* user_data);
PARSE_API int parse_actions_set_inline_handler(
	parse_actions_t* actions,
	parse_action_fn callback,
	void* user_data);
PARSE_API int parse_tree_run_actions(
	const parse_compiled_t* compiled,
	const parse_actions_t* actions,
	parse_tree_t* tree,
	uint8_t traversal_order,
	uint8_t error_policy,
	size_t* out_invoked);

PARSE_API int parse_run(const parse_compiled_t* compiled, const char* source, size_t source_len, parse_tree_t** out_tree);
PARSE_API int parse_reparse_incremental(
	const parse_compiled_t* compiled,
	parse_tree_t* tree,
	size_t start_byte,
	size_t old_end_byte,
	const char* replacement,
	size_t replacement_len,
	parse_incremental_stats_t* out_stats);

PARSE_API void parse_tree_destroy(parse_tree_t* tree);
PARSE_API int parse_tree_is_ok(const parse_tree_t* tree);
PARSE_API uint32_t parse_tree_root(const parse_tree_t* tree);
PARSE_API void* parse_tree_ecrs_context(parse_tree_t* tree);
PARSE_API size_t parse_tree_node_count(const parse_tree_t* tree);
PARSE_API int parse_tree_node_info(const parse_tree_t* tree, uint32_t entity_id, parse_node_info_t* out_info);
PARSE_API uint32_t parse_tree_child_at(const parse_tree_t* tree, uint32_t entity_id, size_t index);
PARSE_API uint16_t parse_tree_node_field(const parse_tree_t* tree, uint32_t entity_id);
PARSE_API uint32_t parse_tree_child_by_field(const parse_tree_t* tree, uint32_t entity_id, uint16_t field_id, size_t occurrence);
PARSE_API uint32_t parse_tree_node_at_offset(const parse_tree_t* tree, size_t byte_offset);
PARSE_API int parse_tree_print_lossless(const parse_tree_t* tree, char** out_text, size_t* out_len);

PARSE_API size_t parse_tree_diagnostic_count(const parse_tree_t* tree);
PARSE_API int parse_tree_diagnostic_at(const parse_tree_t* tree, size_t index, parse_diagnostic_info_t* out_diag);
PARSE_API int parse_tree_render_diagnostics(
	const parse_tree_t* tree,
	const char* filename,
	int use_ansi,
	char** out_text,
	size_t* out_len);

PARSE_API void parse_string_free(char* text);

#ifdef __cplusplus
}
#endif

#endif /* LIBPARSE_H */
