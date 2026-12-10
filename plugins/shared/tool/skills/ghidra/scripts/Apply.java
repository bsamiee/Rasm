import module java.base;

import com.google.common.collect.ImmutableListMultimap;

import ghidra.app.cmd.function.ApplyFunctionSignatureCmd;
import ghidra.app.cmd.function.FunctionRenameOption;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.app.util.NamespaceUtils;
import ghidra.app.util.cparser.C.CParserUtils;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
import ghidra.program.model.address.Address;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeConflictHandler;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.data.InvalidDataTypeException;
import ghidra.program.model.listing.CircularDependencyException;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Variable;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.symbol.Namespace;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolType;
import ghidra.program.model.symbol.SymbolUtilities;
import ghidra.util.data.DataTypeParser;
import ghidra.util.data.DataTypeParser.AllowedDataTypes;
import ghidra.util.exception.CancelledException;
import ghidra.util.exception.DuplicateNameException;
import ghidra.util.exception.InvalidInputException;

import headless.Arguments;
import headless.Functions;
import headless.Report;

import org.apache.commons.lang3.ArrayUtils;
import org.apache.commons.lang3.EnumUtils;
import org.apache.commons.lang3.StringUtils;
import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Apply extends GhidraScript {

    // --- [ROWS]

    enum Kind {
        FUNCTION,
        LABEL
    }

    enum Status {
        NAMED,
        LABELED,
        TYPED,
        REMOVED,
        RENAMED,
        REJECTED
    }

    sealed interface Local {
        record Removal(String local, Predicate<String> matcher) implements Local {}

        record Rename(String local, String name, Optional<String> type) implements Local {}

        static Report.Result<Local> of(String at, String entry) {
            int split = entry.lastIndexOf('=');
            if (split < 0) {
                return new Report.Failure<>(
                        "%s local `%s` holds no `=`".formatted(at, entry.strip()));
            }
            String local = entry.substring(0, split).strip();
            String[] target = StringUtils.stripAll(entry.substring(split + 1).split(":", 2));
            try {
                Predicate<String> matcher =
                        local.startsWith("re:")
                                ? Pattern.compile(local.substring("re:".length()))
                                        .asMatchPredicate()
                                : local::equals;
                return new Report.Success<>(
                        switch (target[0]) {
                            case "" -> new Removal(local, matcher);
                            case String name ->
                                    new Rename(
                                            local,
                                            name,
                                            Optional.ofNullable(ArrayUtils.get(target, 1))
                                                    .filter(Predicate.not(String::isEmpty)));
                        });
            } catch (PatternSyntaxException exception) {
                return new Report.Failure<>(
                        "%s locals regex `%s` did not parse (%s)"
                                .formatted(at, local, exception.getDescription()));
            }
        }
    }

    record Row(
            Address address,
            Optional<String> namespace,
            Optional<String> name,
            Optional<String> prototype,
            Optional<String> comment,
            List<Local> locals,
            Kind kind) {}

    record Outcome(Status status, String row) {
        static Outcome of(Status status, Address address, Report.Result<String> result) {
            return switch (result) {
                case Report.Success(var text) -> new Outcome(status, address + " " + text);
                case Report.Failure(var cause) ->
                        new Outcome(
                                Status.REJECTED,
                                "%s %s: %s"
                                        .formatted(
                                                address,
                                                status.name().toLowerCase(Locale.ROOT),
                                                cause));
            };
        }
    }

    private Report.Result<Row> row(String at, String line) {
        String[] cells = StringUtils.stripAll(line.split("\t", -1));
        IntFunction<Optional<String>> cell =
                index ->
                        Optional.ofNullable(ArrayUtils.get(cells, index))
                                .filter(text -> !text.isEmpty() && !Objects.equals(text, "-"));
        IntFunction<Optional<String>> symbol =
                index ->
                        cell.apply(index)
                                .map(text ->
                                        SymbolUtilities.replaceInvalidChars(
                                                text, SymbolUtilities.USE_UNDERSCORES));
        Report.Result<Address> address =
                switch (currentProgram.getAddressFactory().getAddress(cells[0])) {
                    case null ->
                            new Report.Failure<>(
                                    "%s `%s` names no address".formatted(at, cells[0]));
                    case Address start -> new Report.Success<>(start);
                };
        String named = cell.apply(6).orElseGet(Kind.FUNCTION::name);
        Report.Result<Kind> kind =
                switch (EnumUtils.getEnumIgnoreCase(Kind.class, named)) {
                    case null -> new Report.Failure<>("%s `%s` names no kind".formatted(at, named));
                    case Kind known -> new Report.Success<>(known);
                };
        Report.Result<List<Local>> locals =
                Report.all(
                        cell.apply(5).stream()
                                .flatMap(text -> Arrays.stream(text.split(";")))
                                .filter(Predicate.not(String::isBlank))
                                .map(entry -> Local.of(at, entry)));
        return address.zip(kind, Map::entry)
                .zip(
                        locals,
                        (start, parsed) ->
                                new Row(
                                        start.getKey(),
                                        symbol.apply(1),
                                        symbol.apply(2),
                                        cell.apply(3),
                                        cell.apply(4),
                                        parsed,
                                        start.getValue()));
    }

    // --- [NAMES]

    private Report.Result<String> name(Row row) {
        try {
            Namespace created =
                    NamespaceUtils.createNamespaceHierarchy(
                            row.namespace().orElse(null),
                            null,
                            currentProgram,
                            SourceType.USER_DEFINED);
            Namespace namespace =
                    created.getSymbol().getSymbolType().equals(SymbolType.NAMESPACE)
                            ? NamespaceUtils.convertNamespaceToClass(created)
                            : created;
            return switch (row.kind()) {
                case LABEL -> {
                    Symbol label =
                            currentProgram
                                    .getSymbolTable()
                                    .createLabel(
                                            row.address(),
                                            row.name()
                                                    .orElseThrow(() ->
                                                            new InvalidInputException(
                                                                    "Label row names no label")),
                                            namespace,
                                            SourceType.USER_DEFINED);
                    label.setPrimary();
                    row.comment().ifPresent(text -> setPlateComment(row.address(), text));
                    yield new Report.Success<>(label.getName(true));
                }
                case FUNCTION -> {
                    Function function =
                            Optional.ofNullable(getFunctionAt(row.address()))
                                    .or(() ->
                                            Optional.ofNullable(
                                                    createFunction(row.address(), null)))
                                    .orElseThrow(() ->
                                            new InvalidInputException(
                                                    "No function starts or disassembles here"));
                    if (row.namespace().isPresent()) {
                        function.setParentNamespace(namespace);
                    }
                    if (row.name().isPresent()) {
                        function.setName(row.name().orElseThrow(), SourceType.USER_DEFINED);
                    }
                    row.comment().ifPresent(function::setComment);
                    yield new Report.Success<>(function.getName(true));
                }
            };
        } catch (InvalidInputException
                | DuplicateNameException
                | CircularDependencyException exception) {
            return new Report.Failure<>(
                    Objects.requireNonNullElseGet(exception.getMessage(), exception::toString));
        }
    }

    // --- [LOCALS]

    private static Stream<Outcome> remove(Row row, Function function) {
        return Streams.instancesOf(Local.Removal.class, row.locals())
                .<Report.Result<String>>flatMap(removal -> {
                    var matched =
                            List.of(
                                    function.getLocalVariables(variable ->
                                            removal.matcher().test(variable.getName())));
                    List<String> names = matched.stream().map(Variable::getName).toList();
                    matched.forEach(function::removeVariable);
                    return names.isEmpty()
                            ? Stream.of(
                                    new Report.Failure<>(
                                            "Local `%s` matches no stored local"
                                                    .formatted(removal.local())))
                            : names.stream().map(Report.Success::new);
                })
                .map(result -> Outcome.of(Status.REMOVED, row.address(), result));
    }

    private Stream<Outcome> rename(Row row, Report.Result<DecompileResults> result) {
        DataTypeManager types = currentProgram.getDataTypeManager();
        var parser = new DataTypeParser(types, types, null, AllowedDataTypes.ALL);
        Report.Result<Map<String, HighSymbol>> symbols =
                result.map(decompiled ->
                        decompiled.getHighFunction().getLocalSymbolMap().getNameToSymbolMap());
        return Streams.instancesOf(Local.Rename.class, row.locals())
                .map(rename -> {
                    Report.Result<HighSymbol> symbol =
                            symbols.flatMap(found ->
                                    switch (found.get(rename.local())) {
                                        case null ->
                                                new Report.Failure<>(
                                                        "Local `%s` matches no decompiled local"
                                                                .formatted(rename.local()));
                                        case HighSymbol known -> new Report.Success<>(known);
                                    });
                    try {
                        DataType type =
                                rename.type().isPresent()
                                        ? parser.parse(rename.type().orElseThrow())
                                        : null;
                        if (symbol instanceof Report.Success(var known)) {
                            HighFunctionDBUtil.updateDBVariable(
                                    known, rename.name(), type, SourceType.USER_DEFINED);
                        }
                        return symbol.map(_ ->
                                "%s -> %s"
                                        .formatted(
                                                rename.local(),
                                                rename.type()
                                                        .map(text -> rename.name() + ":" + text)
                                                        .orElseGet(rename::name)));
                    } catch (InvalidDataTypeException
                            | CancelledException
                            | InvalidInputException
                            | DuplicateNameException exception) {
                        return symbol.<String, String>zip(
                                new Report.Failure<>(
                                        Objects.requireNonNullElseGet(
                                                exception.getMessage(), exception::toString)),
                                (_, text) -> text);
                    }
                })
                .map(outcome -> Outcome.of(Status.RENAMED, row.address(), outcome));
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        var usage =
                new Arguments.Usage(
                        getScriptName(),
                        """
                        <report> <rows>...
                        row: <address> <namespace> <name> <prototype> <comment> <locals> <kind> by tab
                        local: <local>=<name>[:<type>] | <local>= | re:<regex>=
                        kind: %s\
                        """
                                .formatted(
                                        Arrays.stream(Kind.values())
                                                .map(kind -> kind.name().toLowerCase(Locale.ROOT))
                                                .collect(Collectors.joining(" | "))));
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> files = usage.operands(args);
        List<Row> rows =
                usage.values(
                        Stream.concat(
                                files.stream()
                                        .<Report.Result<Row>>flatMap(file -> {
                                            var path = Path.of(file);
                                            try {
                                                List<String> lines = Files.readAllLines(path);
                                                return IntStream.range(0, lines.size())
                                                        .filter(index ->
                                                                !lines.get(index).isBlank())
                                                        .filter(index ->
                                                                !lines.get(index).startsWith("#"))
                                                        .mapToObj(index ->
                                                                row(
                                                                        path + ":" + (index + 1),
                                                                        lines.get(index)));
                                            } catch (IOException exception) {
                                                return Stream.of(
                                                        new Report.Failure<>(
                                                                "Rows file `%s` is unreadable, %s"
                                                                        .formatted(
                                                                                file, exception)));
                                            }
                                        }),
                                usage.require(!files.isEmpty(), "rows file")));
        List<Outcome> named =
                rows.stream()
                        .map(row ->
                                Outcome.of(
                                        switch (row.kind()) {
                                            case FUNCTION -> Status.NAMED;
                                            case LABEL -> Status.LABELED;
                                        },
                                        row.address(),
                                        name(row)))
                        .toList();
        List<Map.Entry<Row, Function>> functions =
                rows.stream()
                        .filter(row -> row.kind() == Kind.FUNCTION)
                        .flatMap(row ->
                                Stream.ofNullable(getFunctionAt(row.address()))
                                        .map(function -> Map.entry(row, function)))
                        .toList();
        List<Outcome> typed =
                functions.stream()
                        .flatMap(entry ->
                                entry.getKey().prototype().stream()
                                        .<Report.Result<String>>map(prototype -> {
                                            try {
                                                return switch (CParserUtils.parseSignature(
                                                        null,
                                                        currentProgram,
                                                        prototype.replace("*", "* "),
                                                        false)) {
                                                    case null ->
                                                            new Report.Failure<>(
                                                                    "`%s` holds no function name"
                                                                            .formatted(prototype));
                                                    case FunctionDefinitionDataType definition -> {
                                                        var command =
                                                                new ApplyFunctionSignatureCmd(
                                                                        entry.getKey().address(),
                                                                        definition,
                                                                        SourceType.USER_DEFINED,
                                                                        false,
                                                                        false,
                                                                        DataTypeConflictHandler
                                                                                .DEFAULT_HANDLER,
                                                                        FunctionRenameOption
                                                                                .NO_CHANGE);
                                                        yield runCommand(command)
                                                                ? new Report.Success<>(
                                                                        entry.getValue()
                                                                                .getPrototypeString(
                                                                                        true,
                                                                                        false))
                                                                : new Report.Failure<>(
                                                                        command.getStatusMsg());
                                                    }
                                                };
                                            } catch (ParseException | TokenMgrError exception) {
                                                String reason =
                                                        StringUtils.substringBefore(
                                                                exception.getMessage(),
                                                                System.lineSeparator());
                                                return new Report.Failure<>(
                                                        "`%s` did not parse (%s)"
                                                                .formatted(prototype, reason));
                                            }
                                        })
                                        .map(result ->
                                                Outcome.of(
                                                        Status.TYPED,
                                                        entry.getKey().address(),
                                                        result)))
                        .toList();
        List<Outcome> removed =
                functions.stream()
                        .flatMap(entry -> remove(entry.getKey(), entry.getValue()))
                        .toList();
        SequencedMap<Function, Report.Result<DecompileResults>> decompiled =
                Functions.decompile(
                        currentProgram,
                        functions.stream()
                                .filter(entry ->
                                        entry.getKey().locals().stream()
                                                .anyMatch(Local.Rename.class::isInstance))
                                .map(Map.Entry::getValue)
                                .distinct()
                                .toList(),
                        Map.of(),
                        java.util.function.Function.identity(),
                        monitor);
        List<Outcome> renamed =
                functions.stream()
                        .flatMap(entry ->
                                Stream.ofNullable(decompiled.get(entry.getValue()))
                                        .flatMap(result -> rename(entry.getKey(), result)))
                        .toList();
        ImmutableListMultimap<Status, String> outcomes =
                Stream.of(named, typed, removed, renamed)
                        .flatMap(List::stream)
                        .collect(
                                ImmutableListMultimap.toImmutableListMultimap(
                                        Outcome::status, Outcome::row));
        List<Report.Section> sections =
                Arrays.stream(Status.values())
                        .map(status -> Report.Section.rows(status.name(), outcomes.get(status)))
                        .toList();
        println(Report.write(out, currentProgram, sections, files));
    }
}
