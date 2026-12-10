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
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.FunctionDefinition;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;

import headless.Arguments;
import headless.Functions;
import headless.Report;

import org.apache.commons.collections4.ListUtils;
import org.apache.commons.io.FileUtils;
import org.apache.commons.io.IOUtils;
import org.apache.commons.io.function.IOStream;
import org.apache.commons.lang3.mutable.MutableInt;
import org.apache.commons.lang3.reflect.FieldUtils;

import util.CollectionUtils;

import utilities.util.FileUtilities;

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
                    "(\\*(?:\\s*(?:(?:__)?(?:const|volatile|restrict)|_Atomic)\\b)*)\\s*\\[[^\\]]*\\](?=\\s*[,)])");

    private static final Pattern FLOAT_SUFFIX =
            Pattern.compile(
                    "(?<![\\w.])((?:\\d+\\.\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?|\\d+[eE][-+]?\\d+)(?:[lL]|[fF]16)\\b");

    // --- [ARGUMENTS]

    sealed interface Argument {
        static Report.Result<Argument> of(String token) {
            return switch (token) {
                case String include when include.startsWith("-I") ->
                        Optional.of(Path.of(include.substring(2)).toAbsolutePath().normalize())
                                .filter(Files::isDirectory)
                                .<Report.Result<Argument>>map(
                                        path -> new Report.Success<>(new Include(path)))
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "Include `%s` names no directory"
                                                        .formatted(include)));
                case String define when DEFINE.matcher(define).matches() ->
                        new Report.Success<>(new Define(define));
                case String header when !header.startsWith("-") ->
                        Optional.of(Path.of(header).toAbsolutePath().normalize())
                                .filter(Files::isRegularFile)
                                .<Report.Result<Argument>>map(
                                        path -> new Report.Success<>(new Header(path)))
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "Header `%s` names no file".formatted(header)));
                case String unknown ->
                        new Report.Failure<>(
                                "Argument `%s` matches no usage form".formatted(unknown));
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
                                .matcher(output.toString(StandardCharsets.ISO_8859_1))
                                .replaceAll("$1 *");
                parser.parse(
                        IOUtils.toInputStream(
                                FLOAT_SUFFIX.matcher(pointers).replaceAll("$1"),
                                StandardCharsets.ISO_8859_1));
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
                IOStream.adapt(files)
                        .forEach(file -> {
                            String text = Files.readString(file, StandardCharsets.ISO_8859_1);
                            IOStream.of(
                                            resolve(
                                                    text,
                                                    ListUtils.union(
                                                            includes, List.of(file.getParent())),
                                                    later))
                                    .filter(resolved -> !resolved.equals(text))
                                    .forEach(resolved ->
                                            FileUtils.write(
                                                    copy(overlay, file).toFile(),
                                                    resolved,
                                                    StandardCharsets.ISO_8859_1));
                        });
            }
        }

        private static String resolve(String text, List<Path> current, List<Path> later) {
            String checked =
                    HAS_INCLUDE
                            .matcher(text)
                            .replaceAll(check -> {
                                String name = check.group(2);
                                List<Path> searched =
                                        switch (check.group(1)) {
                                            case null -> current;
                                            case String _ -> later;
                                        };
                                return searched.stream()
                                        .map(Path::toString)
                                        .filter(path -> CParserUtils.getFile(path, name) != null)
                                        .findFirst()
                                        .map(_ -> "1")
                                        .orElse("0");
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
                                                    switch (token) {
                                                        case "-imacros" -> pending.add(token);
                                                        case String argument ->
                                                                sink.push(Argument.of(argument));
                                                    };
                                            case String _ -> sink.push(Macros.read(token));
                                        }),
                                (pending, sink) ->
                                        pending.stream().map(Argument::of).forEach(sink::push)));
    }

    private static <T extends Argument> Stream<T> select(List<Argument> arguments, Class<T> type) {
        return arguments.stream().filter(type::isInstance).map(type::cast);
    }

    // --- [PREPROCESSOR]

    static final class Defines extends DefineTable {
        private static final Pattern TOKEN =
                Pattern.compile(
                        "\"(?:\\\\.|[^\"\\\\])*\"?|'(?:\\\\.|[^'\\\\])*'?|[(),]|[^\"'(),]+");

        @Override
        public String getParams(StringBuffer buf, int start, char endChar) {
            if (start >= buf.length()) {
                return "";
            }
            String text = buf.substring(start);
            String stop = String.valueOf(endChar);
            return Stream.of(text)
                    .filter(_ -> endChar != 0 || (start > 0 && buf.charAt(start - 1) != ','))
                    .flatMap(rest -> TOKEN.matcher(rest).results())
                    .gather(
                            Gatherer.<MatchResult, MutableInt, Integer>ofSequential(
                                    MutableInt::new,
                                    Gatherer.Integrator.ofGreedy((depth, token, sink) -> {
                                        int level =
                                                switch (token.group()) {
                                                    case "(" -> depth.incrementAndGet();
                                                    case ")" -> depth.decrementAndGet();
                                                    case String _ -> depth.intValue();
                                                };
                                        return switch (token.group()) {
                                            case String group
                                                    when level < 0
                                                            || (level == 0 && group.equals(stop)) ->
                                                    sink.push(token.start());
                                            case String group
                                                    when level == 0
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
                        definition.isEquivalentSignature(function.getSignature(true))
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
            List<Include> includes = select(arguments, Include.class).toList();
            List<Path> directories = includes.stream().map(Include::directory).toList();
            List<Path> overlays =
                    IntStream.range(0, includes.size())
                            .mapToObj(index -> overlay.resolve(Integer.toString(index)))
                            .toList();
            var cpp = new PreProcessor(InputStream.nullInputStream());
            FieldUtils.writeField(cpp, "defs", new Defines(), true);
            cpp.setArgs(select(arguments, Define.class).map(Define::option).toArray(String[]::new));
            cpp.addIncludePaths(
                    IOStream.adapt(IntStream.range(0, includes.size()).boxed())
                            .flatMap(index -> {
                                includes.get(index)
                                        .patch(
                                                overlays.get(index),
                                                directories,
                                                directories.subList(index + 1, directories.size()));
                                return IOStream.of(overlays.get(index), directories.get(index));
                            })
                            .map(Path::toString)
                            .toArray(String[]::new));
            cpp.setMonitor(monitor);
            cpp.setOutputStream(OutputStream.nullOutputStream());
            String prelude =
                    Stream.concat(
                                    select(arguments, Macros.class).map(Macros::defines),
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
                    select(arguments, Header.class)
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
            var applied = definitions.stream().flatMap(this::applied).toList();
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
            FileUtilities.deleteDir(overlay);
        }
    }
}
