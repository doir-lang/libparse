/// CLI tool generating Phase-1 typed ECRS CST D bindings from one or more `.peg` grammar files.
/// Usage: `parse-codegen [--module=name] [-o output.d] [--include-trivia] grammar.peg [extension.peg ...]`
module codegen_cli;

static import fp.io;
static import fp.io.file;
static import fp.string;
static import parse.codegen;
static import parse.grammar;
static import parse.peg;

@nogc nothrow:

/// Runs the Phase-1 binding generator CLI.
///
/// Params:
///   argumentCount = Number of command-line arguments.
///   argumentValues = NUL-terminated argument strings.
///
/// Returns: Zero on success, or non-zero on invalid arguments, I/O error, or PEG error.
extern(C) int main(int argumentCount, const(char)** argumentValues) @trusted {
	parse.codegen.CodegenOptions options;
	const(char)[] outputPath = null;
	parse.grammar.Grammar grammar;
	scope(exit) parse.grammar.free(grammar);
	size_t filesLoaded = 0;

	foreach (index; 1 .. cast(size_t) argumentCount) {
		const argument = fp.string.sliceTerminated(argumentValues[index]);
		if (fp.string.startsWith(argument, "--module=", 0)) {
			options.moduleName = argument[9 .. $];
		} else if (argument == "--include-trivia") {
			options.triviaAccessors = parse.codegen.TriviaAccessorMode.includeTrivia;
		} else if (argument == "-o" && index + 1 < cast(size_t) argumentCount) {
			outputPath = fp.string.sliceTerminated(argumentValues[index + 1]);
		} else if (index > 1 && fp.string.sliceTerminated(argumentValues[index - 1]) == "-o") {
			continue;
		} else {
			auto source = fp.io.file.readFile(argument);
			if (source.isNull) {
				cast(void) fp.io.writeAll(fp.io.Console.error, "error: failed to read PEG file\n");
				return 1;
			}
			scope(exit) fp.string.free(source.get);
			auto loaded = parse.peg.parsePegInto(grammar, fp.string.slice(source.get));
			scope(exit) parse.peg.free(loaded);
			if (!loaded.ok) {
				cast(void) fp.io.writeAll(fp.io.Console.error, "error: ");
				cast(void) fp.io.writeAll(fp.io.Console.error, fp.string.slice(loaded.errorMessage));
				cast(void) fp.io.writeAll(fp.io.Console.error, "\n");
				return 1;
			}
			filesLoaded++;
		}
	}
	if (filesLoaded == 0) {
		cast(void) fp.io.writeAll(fp.io.Console.error, "usage: parse-codegen [--module=name] [-o output.d] [--include-trivia] grammar.peg [extension.peg ...]\n");
		return 2;
	}
	auto generated = parse.codegen.generateDBindings(grammar, options);
	if (generated.isNull) {
		cast(void) fp.io.writeAll(fp.io.Console.error, "error: failed to generate bindings\n");
		return 1;
	}
	scope(exit) fp.string.free(generated.get);
	if (outputPath.length > 0) {
		if (!fp.io.file.writeFile(outputPath, fp.string.slice(generated.get))) {
			cast(void) fp.io.writeAll(fp.io.Console.error, "error: failed to write output file\n");
			return 1;
		}
	} else {
		cast(void) fp.io.writeAll(fp.io.Console.output, fp.string.slice(generated.get));
	}
	return 0;
}
