package headers;

import module java.base;

import ghidra.app.util.cparser.C.CParser;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
import ghidra.app.util.cparser.CPP.DefineTable;
import ghidra.app.util.cparser.CPP.PreProcessor;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.FunctionDefinition;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.reflect.FieldUtils;
import org.apache.commons.lang3.stream.Streams;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Frontend {
    private static final List<String> BUILTINS =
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

    private static final class MacroTable extends DefineTable {
        private static final Pattern LITERAL =
                Pattern.compile("\"(?:\\\\.|[^\"\\\\])*+\"|'(?:\\\\.|[^'\\\\])*+'");

        // DefineTable.getParams reads a StringBuffer, which no StringBuilder replaces
        @Override
        @SuppressWarnings("JdkObsolete")
        public String getParams(StringBuffer buf, int start, char endChar) {
            String rest = start < buf.length() ? buf.substring(start) : "";
            boolean variadic =
                    endChar == 0
                            && (start == 0 || (!rest.isEmpty() && buf.charAt(start - 1) == ','));
            var masked =
                    new StringBuffer(
                            LITERAL.matcher(rest)
                                    .replaceAll(text -> "_".repeat(text.end() - text.start())));
            return variadic
                    ? rest
                    : rest.substring(0, super.getParams(masked, 0, endChar).length());
        }
    }

    private final DataTypeManager types;
    private final PreProcessor preprocessor;
    private final CParser parser;

    public Frontend(
            DataTypeManager types, List<Path> searchPath, List<String> defines, List<String> macros)
            throws ghidra.app.util.cparser.CPP.ParseException, IllegalAccessException {
        this.types = types;
        this.preprocessor = new PreProcessor(InputStream.nullInputStream());
        FieldUtils.writeField(preprocessor, "defs", new MacroTable(), true);
        preprocessor.setArgs(defines.toArray(String[]::new));
        searchPath.forEach(directory -> preprocessor.addIncludePath(directory.toString()));
        preprocessor.setMonitor(Script.MONITOR.get());
        preprocessor.setOutputStream(OutputStream.nullOutputStream());
        String prelude =
                Stream.concat(macros.stream(), BUILTINS.stream().map("#define "::concat))
                        .collect(Collectors.joining("\n", "", "\n"));
        preprocessor.ReInit(Reader.of(prelude));
        preprocessor.Input();
        this.parser = new CParser(types, true, null);
        parser.setMonitor(Script.MONITOR.get());
    }

    // --- [PARSING]

    public record Parsed(
            Result.Parts<String> headers,
            List<FunctionDefinition> functions,
            String preprocessor,
            String parser) {}

    public Parsed parse(Map<Path, Path> sources) {
        Result.Parts<String> headers =
                Result.partition(
                        sources.entrySet().stream()
                                .map(entry -> parse(entry.getKey(), entry.getValue())));
        preprocessor.getDefinitions().populateDefineEquates(null, types);
        List<FunctionDefinition> functions =
                Streams.instancesOf(FunctionDefinition.class, parser.getFunctions().values())
                        .sorted(Comparator.comparing(FunctionDefinition::getName))
                        .toList();
        return new Parsed(
                headers, functions, preprocessor.getParseMessages(), parser.getParseMessages());
    }

    private Result<String> parse(Path header, Path source) {
        return preprocess(source)
                .flatMap(text -> declare(header, text))
                .mapFaults(fault -> new Fault.Within("Header", header, fault));
    }

    private Result<String> preprocess(Path source) {
        var output = new ByteArrayOutputStream();
        preprocessor.setOutputStream(output);
        return Result.attempt(
                        () -> preprocessor.parse(source.toString()),
                        ghidra.app.util.cparser.CPP.ParseException.class,
                        ghidra.app.util.cparser.CPP.TokenMgrError.class)
                .flatMap(read ->
                        Result.cond(
                                read,
                                output.toString(Charset.defaultCharset()),
                                new Fault.Refused("file is unreadable")));
    }

    // --- [DECLARATIONS]

    private static final Pattern ARRAY_PARAMETER =
            Pattern.compile(
                    "(\\*(?:\\s*(?:(?:__)?(?:const|volatile|restrict)|_Atomic)(?!\\w))*)\\s*\\[[^\\]]*\\](?=\\s*[,)])");

    private static final Pattern FLOAT_SUFFIX =
            Pattern.compile(
                    "(?<![\\w.])((?:\\d+\\.\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?|\\d+[eE][-+]?\\d+)(?:[lL]|[fF]16)(?!\\w)");

    private Result<String> declare(Path header, String text) {
        String pointers = ARRAY_PARAMETER.matcher(text).replaceAll("$1 *");
        String declarations = FLOAT_SUFFIX.matcher(pointers).replaceAll("$1");
        parser.setParseFileName(header.toString());
        return Result.attempt(
                        () -> parser.parse(declarations), ParseException.class, TokenMgrError.class)
                .map(_ -> header.toString());
    }
}
