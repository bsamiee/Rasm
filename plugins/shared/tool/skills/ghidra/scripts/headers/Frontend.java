package headers;

import module java.base;

import ghidra.app.util.cparser.C.CParser;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.CPP.PreProcessor;
import ghidra.app.util.cparser.CPP.TokenMgrError;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.FunctionDefinition;
import ghidra.util.task.TaskMonitor;

import headless.Result;

import org.apache.commons.lang3.reflect.FieldUtils;

// --- [SERVICES] ------------------------------------------------------------------------

public record Frontend(PreProcessor preprocessor, CParser parser) {
    private static final List<String> PRELUDE =
            List.of(
                    "__has_cpp_attribute(x) 0",
                    "__has_builtin(x) 0",
                    "__has_feature(x) 0",
                    "__has_attribute(x) 0",
                    "__has_extension(x) 0",
                    "__has_include(x) 1",
                    "__builtin_va_list void *",
                    "__int128_t int16",
                    "__uint128_t uint16",
                    "_Float16 float2",
                    "__FLT_EVAL_METHOD__ 0",
                    "restrict",
                    "__CF_ENUM_FIXED_IS_AVAILABLE 0");

    private static final Pattern ARRAY_PARAMETER =
            Pattern.compile(
                    "(\\*(?:\\s*(?:(?:__)?(?:const|volatile|restrict)|_Atomic)(?!\\w))*)\\s*\\[[^\\]]*\\](?=\\s*[,)])");

    private static final Pattern FLOAT_SUFFIX =
            Pattern.compile(
                    "(?<![\\w.])((?:\\d+\\.\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?|\\d+[eE][-+]?\\d+)(?:[lL]|[fF]16)(?!\\w)");

    public static Frontend open(
            DataTypeManager types,
            Stream<Path> searchPath,
            List<String> defines,
            List<String> macros,
            TaskMonitor monitor)
            throws ghidra.app.util.cparser.CPP.ParseException, IllegalAccessException {
        var preprocessor = new PreProcessor(InputStream.nullInputStream());
        FieldUtils.writeField(preprocessor, "defs", new MacroTable(), true);
        preprocessor.setArgs(defines.toArray(String[]::new));
        searchPath.map(Path::toString).forEach(preprocessor::addIncludePath);
        preprocessor.setMonitor(monitor);
        preprocessor.setOutputStream(OutputStream.nullOutputStream());
        preprocessor.ReInit(
                new StringReader(
                        Stream.concat(macros.stream(), PRELUDE.stream().map("#define "::concat))
                                .collect(Collectors.joining("\n", "", "\n"))));
        preprocessor.Input();
        var parser = new CParser(types, true, null);
        parser.setMonitor(monitor);
        return new Frontend(preprocessor, parser);
    }

    // --- [PARSING]

    public Result<String> parse(Path header, Path source) {
        var output = new ByteArrayOutputStream();
        preprocessor.setOutputStream(output);
        try {
            return preprocessor.parse(source.toString())
                    ? declare(header, output.toString(Charset.defaultCharset()))
                    : new Result.Failure<>("%s\nFile is unreadable".formatted(header));
        } catch (ghidra.app.util.cparser.CPP.ParseException | TokenMgrError exception) {
            return new Result.Failure<>(header + "\n" + Result.cause(exception));
        }
    }

    private Result<String> declare(Path header, String text) {
        parser.setParseFileName(header.toString());
        try {
            parser.parse(
                    FLOAT_SUFFIX
                            .matcher(ARRAY_PARAMETER.matcher(text).replaceAll("$1 *"))
                            .replaceAll("$1"));
            return new Result.Success<>(header.toString());
        } catch (ParseException | ghidra.app.util.cparser.C.TokenMgrError exception) {
            return new Result.Failure<>(header + "\n" + Result.cause(exception));
        }
    }

    // --- [RESULTS]

    public List<FunctionDefinition> functions() {
        return parser.getFunctions().values().stream()
                .flatMap(type ->
                        type instanceof FunctionDefinition definition
                                ? Stream.of(definition)
                                : Stream.empty())
                .sorted(Comparator.comparing(FunctionDefinition::getName))
                .toList();
    }

    public List<String> preprocessorMessages() {
        return preprocessor.getParseMessages().lines().toList();
    }

    public List<String> parserMessages() {
        return parser.getParseMessages().lines().toList();
    }

    public void equate(DataTypeManager types) {
        preprocessor.getDefinitions().populateDefineEquates(null, types);
    }
}
