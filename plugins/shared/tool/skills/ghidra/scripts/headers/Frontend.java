package headers;

import module java.base;

import ghidra.app.util.cparser.C.CParser;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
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

    private static final Pattern ARRAY_PARAMETER =
            Pattern.compile(
                    "(\\*(?:\\s*(?:(?:__)?(?:const|volatile|restrict)|_Atomic)(?!\\w))*)\\s*\\[[^\\]]*\\](?=\\s*[,)])");

    private static final Pattern FLOAT_SUFFIX =
            Pattern.compile(
                    "(?<![\\w.])((?:\\d+\\.\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?|\\d+[eE][-+]?\\d+)(?:[lL]|[fF]16)(?!\\w)");

    private final DataTypeManager types;
    private final PreProcessor preprocessor;
    private final CParser parser;

    public Frontend(
            DataTypeManager types, Stream<Path> searchPath, List<String> defines, List<String> macros)
            throws ghidra.app.util.cparser.CPP.ParseException, IllegalAccessException {
        this.types = types;
        this.preprocessor = new PreProcessor(InputStream.nullInputStream());
        FieldUtils.writeField(preprocessor, "defs", new MacroTable(), true);
        preprocessor.setArgs(defines.toArray(String[]::new));
        searchPath.map(Path::toString).forEach(preprocessor::addIncludePath);
        preprocessor.setMonitor(Script.MONITOR.get());
        preprocessor.setOutputStream(OutputStream.nullOutputStream());
        preprocessor.ReInit(
                Reader.of(
                        Stream.concat(macros.stream(), BUILTINS.stream().map("#define "::concat))
                                .collect(Collectors.joining("\n", "", "\n"))));
        preprocessor.Input();
        this.parser = new CParser(types, true, null);
        parser.setMonitor(Script.MONITOR.get());
    }

    // --- [PARSING]

    public Result<String> parse(Path header, Path source) {
        var output = new ByteArrayOutputStream();
        preprocessor.setOutputStream(output);
        return Result.<Boolean>attempt(
                        () -> preprocessor.parse(source.toString()),
                        ghidra.app.util.cparser.CPP.ParseException.class,
                        ghidra.app.util.cparser.CPP.TokenMgrError.class)
                .flatMap(read ->
                        Result.cond(
                                read,
                                () -> output.toString(Charset.defaultCharset()),
                                () -> new Fault.Refused("file is unreadable")))
                .flatMap(text -> declare(header, text))
                .mapFaults(fault -> new Fault.Within("Header", header, fault));
    }

    private Result<String> declare(Path header, String text) {
        parser.setParseFileName(header.toString());
        return Result.attempt(
                        () -> parser.parse(
                                FLOAT_SUFFIX
                                        .matcher(ARRAY_PARAMETER.matcher(text).replaceAll("$1 *"))
                                        .replaceAll("$1")),
                        ParseException.class,
                        TokenMgrError.class)
                .map(_ -> header.toString());
    }

    // --- [RESULTS]

    public List<FunctionDefinition> functions() {
        return Streams.instancesOf(FunctionDefinition.class, parser.getFunctions().values())
                .sorted(Comparator.comparing(FunctionDefinition::getName))
                .toList();
    }

    public List<String> preprocessorMessages() {
        return preprocessor.getParseMessages().lines().toList();
    }

    public List<String> parserMessages() {
        return parser.getParseMessages().lines().toList();
    }

    public void equate() {
        preprocessor.getDefinitions().populateDefineEquates(null, types);
    }
}
