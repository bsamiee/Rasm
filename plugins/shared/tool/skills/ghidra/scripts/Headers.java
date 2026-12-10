import module java.base;

import ghidra.app.cmd.function.ApplyFunctionDataTypesCmd;
import ghidra.app.script.GhidraScript;
import ghidra.app.util.cparser.C.CParser;
import ghidra.app.util.cparser.C.CParserUtils;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.CPP.DefineTable;
import ghidra.app.util.cparser.CPP.PreProcessor;
import ghidra.app.util.cparser.CPP.TokenMgrError;
import ghidra.framework.Application;
import ghidra.program.model.data.CategoryPath;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.FunctionDefinition;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;

import headless.Arguments;
import headless.Functions;
import headless.Report;

import org.apache.commons.io.FileUtils;
import org.apache.commons.lang3.mutable.MutableInt;
import org.apache.commons.lang3.reflect.FieldUtils;
import org.apache.commons.lang3.stream.Streams;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Headers extends GhidraScript {

    // --- [PATTERNS]

    private static final Pattern DEFINE = Pattern.compile("-D[A-Za-z_]\\w*(=.*)?");

    private static final Pattern HAS_INCLUDE =
            Pattern.compile("__has_include(_next)?\\s*\\(\\s*[<\"]([^>\"]+)[>\"]\\s*\\)");

    private static final Pattern SCOPED_CONDITION =
            Pattern.compile("(?m)^(\\s*#\\s*(?:el)?if)\\b.*::.*$");

    private static final Pattern ARRAY_PARAMETER =
            Pattern.compile(
                    "(\\*(?:\\s*(?:(?:__)?(?:const|volatile|restrict)|_Atomic)(?!\\w))*)\\s*\\[[^\\]]*\\](?=\\s*[,)])");

    private static final Pattern FLOAT_SUFFIX =
            Pattern.compile(
                    "(?<![\\w.])((?:\\d+\\.\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?|\\d+[eE][-+]?\\d+)(?:[lL]|[fF]16)(?!\\w)");

    // --- [ARGUMENTS]

    sealed interface Argument {
        static Report.Result<Argument> of(String token) {
            return switch (token) {
                case String _ when token.startsWith("-I") ->
                        Optional.of(Path.of(token.substring(2)).toAbsolutePath().normalize())
                                .filter(Files::isDirectory)
                                .<Report.Result<Argument>>map(
                                        path -> new Report.Success<>(new Include(path)))
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "Include `%s` names no directory"
                                                        .formatted(token)));
                case String _ when DEFINE.matcher(token).matches() ->
                        new Report.Success<>(new Define(token));
                case String _ when !token.startsWith("-") ->
                        Optional.of(Path.of(token).toAbsolutePath().normalize())
                                .filter(Files::isRegularFile)
                                .<Report.Result<Argument>>map(
                                        path -> new Report.Success<>(new Header(path)))
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "Header `%s` names no file".formatted(token)));
                case String _ ->
                        new Report.Failure<>(
                                "Argument `%s` matches no usage form".formatted(token));
            };
        }
    }

    record Header(Path file) implements Argument {
        Report.Result<String> parse(Path source, PreProcessor cpp, CParser parser) {
            var output = new ByteArrayOutputStream();
            cpp.setOutputStream(output);
            try {
                if (!cpp.parse(source.toString())) {
                    return new Report.Failure<>("%s\nFile is unreadable".formatted(file));
                }
                parser.setParseFileName(file.toString());
                String pointers =
                        ARRAY_PARAMETER
                                .matcher(output.toString(Charset.defaultCharset()))
                                .replaceAll("$1 *");
                parser.parse(FLOAT_SUFFIX.matcher(pointers).replaceAll("$1"));
                return new Report.Success<>(file.toString());
            } catch (ParseException
                    | ghidra.app.util.cparser.CPP.ParseException
                    | TokenMgrError exception) {
                return new Report.Failure<>(
                        file
                                + "\n"
                                + Objects.requireNonNullElseGet(
                                        exception.getMessage(), exception::toString));
            }
        }
    }

    record Include(Path directory) implements Argument {
        Path copy(Path overlay, Path file) {
            return overlay.resolve(directory.relativize(file));
        }

        Optional<Path> source(Path overlay, Path header) {
            return Optional.of(header)
                    .filter(file -> file.startsWith(directory))
                    .map(file -> copy(overlay, file))
                    .filter(Files::isRegularFile);
        }

        void patch(Path overlay, List<Path> includes, List<Path> later) throws IOException {
            try (Stream<Path> files =
                    Files.find(directory, Integer.MAX_VALUE, (_, file) -> file.isRegularFile())) {
                for (Path file : files.toList()) {
                    String text = Files.readString(file, StandardCharsets.ISO_8859_1);
                    String resolved =
                            resolve(
                                    text,
                                    Stream.concat(includes.stream(), Stream.of(file.getParent()))
                                            .toList(),
                                    later);
                    if (!resolved.equals(text)) {
                        FileUtils.write(
                                copy(overlay, file).toFile(),
                                resolved,
                                StandardCharsets.ISO_8859_1);
                    }
                }
            }
        }

        private static String resolve(String text, List<Path> current, List<Path> later) {
            String checked =
                    HAS_INCLUDE
                            .matcher(text)
                            .replaceAll(check -> {
                                String name = check.group(2);
                                return (check.group(1) == null ? current : later)
                                                .stream()
                                                        .map(Path::toString)
                                                        .anyMatch(path ->
                                                                CParserUtils.getFile(path, name)
                                                                        != null)
                                        ? "1"
                                        : "0";
                            });
            return SCOPED_CONDITION.matcher(checked).replaceAll("$1 0");
        }
    }

    record Define(String option) implements Argument {}

    record Macros(String defines) implements Argument {
        static Report.Result<Argument> read(String file) {
            try {
                return new Report.Success<>(new Macros(Files.readString(Path.of(file))));
            } catch (IOException exception) {
                return new Report.Failure<>(
                        "Macros file `%s` is unreadable, %s".formatted(file, exception));
            }
        }
    }

    private static Stream<Report.Result<Argument>> arguments(List<String> tokens) {
        return tokens.stream()
                .gather(
                        Gatherer.<String, Deque<String>, Report.Result<Argument>>ofSequential(
                                ArrayDeque::new,
                                Gatherer.Integrator.ofGreedy((pending, token, sink) ->
                                        switch (pending.poll()) {
                                            case null ->
                                                    Objects.equals(token, "-imacros")
                                                            ? pending.add(token)
                                                            : sink.push(Argument.of(token));
                                            case String _ -> sink.push(Macros.read(token));
                                        }),
                                (pending, sink) ->
                                        pending.stream().map(Argument::of).forEach(sink::push)));
    }

    // --- [PREPROCESSOR]

    static final class Defines extends DefineTable {
        private static final Pattern TOKEN =
                Pattern.compile(
                        "\"(?:\\\\.|[^\"\\\\])*\"?|'(?:\\\\.|[^'\\\\])*'?|[(),]|[^\"'(),]+");

        @Override
        public String getParams(StringBuffer buf, int start, char endChar) {
            String text = buf.substring(Math.min(start, buf.length()));
            if (text.isEmpty() || (endChar == 0 && (start == 0 || buf.charAt(start - 1) == ','))) {
                return text;
            }
            String stop = String.valueOf(endChar);
            return TOKEN.matcher(text)
                    .results()
                    .gather(
                            Gatherer.<MatchResult, MutableInt, Integer>ofSequential(
                                    MutableInt::new,
                                    Gatherer.Integrator.ofGreedy((state, token, sink) -> {
                                        int depth =
                                                state.addAndGet(
                                                        switch (token.group()) {
                                                            case "(" -> 1;
                                                            case ")" -> -1;
                                                            case String _ -> 0;
                                                        });
                                        return switch (token.group()) {
                                            case String group
                                                    when depth < 0
                                                            || (depth == 0
                                                                    && Objects.equals(
                                                                            group, stop)) ->
                                                    sink.push(token.start());
                                            case String group
                                                    when depth == 0
                                                            && endChar == 0
                                                            && Objects.equals(group, ")") ->
                                                    sink.push(token.end());
                                            case String _ -> true;
                                        };
                                    })))
                    .findFirst()
                    .map(end -> text.substring(0, end))
                    .orElse(text);
        }
    }

    // --- [SIGNATURES]

    private Stream<Report.Result<String>> applied(FunctionDefinition definition) {
        return Stream.of(definition.getName(), "_" + definition.getName())
                .map(currentProgram.getSymbolTable()::getSymbols)
                .flatMap(CollectionUtils::asStream)
                .map(Symbol::getObject)
                .filter(Function.class::isInstance)
                .map(Function.class::cast)
                .map(Functions::target)
                .distinct()
                .sorted(Functions.BY_ENTRY)
                .map(function ->
                        definition.isEquivalentSignature(
                                        new FunctionDefinitionDataType(
                                                CategoryPath.ROOT,
                                                definition.getName(),
                                                function.getSignature(true)))
                                ? new Report.Success<>(
                                        "%s %s"
                                                .formatted(
                                                        function.getEntryPoint(),
                                                        function.getPrototypeString(true, false)))
                                : new Report.Failure<>(
                                        "%s %s keeps %s"
                                                .formatted(
                                                        function.getEntryPoint(),
                                                        definition.getPrototypeString(),
                                                        function.getPrototypeString(true, false))));
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        var usage =
                new Arguments.Usage(
                        getScriptName(),
                        "<report> <header>... [-I<dir>]... [-D<name>[=<value>]]... [-imacros"
                                + " <file>]...");
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> tokens = usage.operands(args);
        List<Report.Result<Argument>> results = arguments(tokens).toList();
        List<Argument> arguments =
                usage.values(
                        Stream.concat(
                                results.stream(),
                                usage.require(
                                        results.stream()
                                                .flatMap(Report.Result::values)
                                                .anyMatch(Header.class::isInstance),
                                        "header")));
        Path overlay =
                Files.createTempDirectory(Application.getUserTempDirectory().toPath(), "headers");
        try {
            List<Include> includes = Streams.instancesOf(Include.class, arguments).toList();
            List<Path> directories = includes.stream().map(Include::directory).toList();
            List<Path> overlays =
                    IntStream.range(0, includes.size())
                            .mapToObj(index -> overlay.resolve(Integer.toString(index)))
                            .toList();
            var cpp = new PreProcessor(InputStream.nullInputStream());
            FieldUtils.writeField(cpp, "defs", new Defines(), true);
            cpp.setArgs(
                    Streams.instancesOf(Define.class, arguments)
                            .map(Define::option)
                            .toArray(String[]::new));
            for (int index = 0; index < includes.size(); index++) {
                includes.get(index)
                        .patch(
                                overlays.get(index),
                                directories,
                                directories.subList(index + 1, directories.size()));
                cpp.addIncludePath(overlays.get(index).toString());
                cpp.addIncludePath(directories.get(index).toString());
            }
            cpp.setMonitor(monitor);
            cpp.setOutputStream(OutputStream.nullOutputStream());
            String prelude =
                    Stream.concat(
                                    Streams.instancesOf(Macros.class, arguments)
                                            .map(Macros::defines),
                                    Stream.of(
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
                                                    "__CF_ENUM_FIXED_IS_AVAILABLE 0")
                                            .map("#define "::concat))
                            .collect(Collectors.joining("\n", "", "\n"));
            cpp.ReInit(new StringReader(prelude));
            cpp.Input();
            var parser = new CParser(currentProgram.getDataTypeManager(), true, null);
            parser.setMonitor(monitor);
            List<Report.Result<String>> parsed =
                    Streams.instancesOf(Header.class, arguments)
                            .map(header ->
                                    header.parse(
                                            IntStream.range(0, includes.size())
                                                    .mapToObj(index ->
                                                            includes.get(index)
                                                                    .source(
                                                                            overlays.get(index),
                                                                            header.file()))
                                                    .flatMap(Optional::stream)
                                                    .findFirst()
                                                    .orElse(header.file()),
                                            cpp,
                                            parser))
                            .toList();
            cpp.getDefinitions().populateDefineEquates(null, currentProgram.getDataTypeManager());
            List<FunctionDefinition> definitions =
                    parser.getFunctions().values().stream()
                            .filter(FunctionDefinition.class::isInstance)
                            .map(FunctionDefinition.class::cast)
                            .sorted(Comparator.comparing(DataType::getName))
                            .toList();
            definitions.stream()
                    .map(DataType::getCategoryPath)
                    .distinct()
                    .map(currentProgram.getDataTypeManager()::getCategory)
                    .forEach(category ->
                            runCommand(
                                    new ApplyFunctionDataTypesCmd(
                                            category, null, SourceType.USER_DEFINED, true, false)));
            List<Report.Result<String>> applied =
                    definitions.stream().flatMap(this::applied).toList();
            var sections =
                    List.of(
                            Report.Section.rows(
                                    "PARSED",
                                    parsed.stream().flatMap(Report.Result::values).toList()),
                            Report.Section.comments(
                                    "FAILED",
                                    parsed.stream().flatMap(Report.Result::failures).toList()),
                            Report.Section.comments(
                                    "PREPROCESSOR", cpp.getParseMessages().lines().toList()),
                            Report.Section.comments(
                                    "PARSER", parser.getParseMessages().lines().toList()),
                            Report.Section.rows(
                                    "APPLIED",
                                    applied.stream().flatMap(Report.Result::values).toList()),
                            Report.Section.rows(
                                    "REJECTED",
                                    applied.stream().flatMap(Report.Result::failures).toList()));
            println(Report.write(out, currentProgram, sections, tokens));
        } finally {
            FileUtils.deleteQuietly(overlay.toFile());
        }
    }
}
