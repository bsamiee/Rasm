package annotation;

import module java.base;

import com.google.common.collect.Maps;
import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SymbolUtilities;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.EnumUtils;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Row {
    Address address();

    Optional<String> namespace();

    record Procedure(
            Address address,
            Optional<String> namespace,
            Optional<String> name,
            Optional<String> prototype,
            Optional<String> comment,
            List<Local> locals)
            implements Row {
        public <L extends Local> Stream<L> locals(Class<L> kind) {
            return locals.stream().filter(kind::isInstance).map(kind::cast);
        }
    }

    record Label(Address address, Optional<String> namespace, String name, Optional<String> comment)
            implements Row {}

    enum Kind {
        FUNCTION,
        LABEL
    }

    // --- [LOCALS]

    sealed interface Local {}

    record Removal(String local, Predicate<String> matcher) implements Local {}

    record Rename(String local, String name, Optional<String> type) implements Local {
        String text() {
            return "%s -> %s".formatted(local, type.map(each -> name + ":" + each).orElse(name));
        }
    }

    Pattern LOCAL =
            Pattern.compile("\\s*((re:)?(.*?))\\s*=\\s*([^:=]*?)\\s*(?::\\s*([^=]*?)\\s*)?");

    private static Result<Local> local(String entry) {
        Matcher parts = LOCAL.matcher(entry);
        if (!parts.matches()) {
            return new Result.Failure<>(new Fault.Invalid("Local", entry, "holds no `=`"));
        }
        String local = parts.group(1);
        String name = parts.group(4);
        boolean regex = parts.group(2) != null;
        if (name.isEmpty()) {
            int flags = regex ? 0 : Pattern.LITERAL;
            return Result.attempt(
                            () -> Pattern.compile(parts.group(3), flags).asMatchPredicate(),
                            PatternSyntaxException.class)
                    .<Local>map(matcher -> new Removal(local, matcher))
                    .mapFaults(fault -> new Fault.Within("Local", local, fault));
        }
        Optional<String> type =
                Optional.ofNullable(parts.group(5)).filter(Predicate.not(String::isEmpty));
        return Result.cond(
                !regex,
                () -> new Rename(local, name, type),
                new Fault.Invalid("Local", local, "renames by regex, which names no single local"));
    }

    // --- [CELLS]

    enum Cell {
        ADDRESS,
        NAMESPACE,
        NAME,
        PROTOTYPE,
        COMMENT,
        LOCALS,
        KIND
    }

    record Cells(Map<Cell, String> present) {
        static Cells read(String line) {
            return new Cells(
                    Streams.zip(
                                    Arrays.stream(Cell.values()),
                                    Arrays.stream(line.split("\t", -1)).map(String::strip),
                                    Map::entry)
                            .filter(cell ->
                                    !cell.getValue().isEmpty() && !"-".equals(cell.getValue()))
                            .collect(
                                    Maps.toImmutableEnumMap(
                                            Map.Entry::getKey, Map.Entry::getValue)));
        }

        Optional<String> text(Cell cell) {
            return Optional.ofNullable(present.get(cell));
        }

        Optional<String> symbol(Cell cell) {
            return text(cell)
                    .map(text ->
                            SymbolUtilities.replaceInvalidChars(
                                    text, SymbolUtilities.USE_UNDERSCORES));
        }
    }

    private static <E extends Enum<E>> String names(Class<E> cases, String form, String delimiter) {
        return Arrays.stream(cases.getEnumConstants())
                .map(each -> form.formatted(each.name().toLowerCase(Locale.ROOT)))
                .collect(Collectors.joining(delimiter));
    }

    static String form() {
        return """
        <rows>...
        row: %s by tab
        local: <local>=<name>[:<type>] | <local>= | re:<regex>=
        kind: %s\
        """
                .formatted(names(Cell.class, "<%s>", " "), names(Kind.class, "%s", " | "));
    }

    // --- [PARSING]

    static Result<List<Row>> read(Path file, Program program) {
        return Result.attempt(() -> Files.readAllLines(file), IOException.class)
                .mapFaults(fault -> new Fault.Within("Rows file", file, fault))
                .flatMap(lines -> Result.all(rows(file, lines, program)));
    }

    private static Stream<Result<Row>> rows(Path file, List<String> lines, Program program) {
        return Streams.mapWithIndex(
                        lines.stream(),
                        (line, index) ->
                                line.isBlank() || line.startsWith("#")
                                        ? Stream.<Result<Row>>empty()
                                        : Stream.of(
                                                parse(Cells.read(line), program)
                                                        .mapFaults(fault ->
                                                                new Fault.AtLine(
                                                                        file, index + 1, fault))))
                .flatMap(Function.identity());
    }

    private static Result<Row> parse(Cells cells, Program program) {
        Optional<String> namespace = cells.symbol(Cell.NAMESPACE);
        Optional<String> name = cells.symbol(Cell.NAME);
        Optional<String> comment = cells.text(Cell.COMMENT);
        Result<Address> address = Script.address(program, cells.text(Cell.ADDRESS).orElse("-"));
        String kind = cells.text(Cell.KIND).orElseGet(Kind.FUNCTION::name);
        return switch (EnumUtils.getEnumIgnoreCase(Kind.class, kind)) {
            case null ->
                    address.zip(
                            new Result.Failure<Row>(
                                    new Fault.Invalid("Kind", kind, "names no kind")),
                            (_, row) -> row);
            case FUNCTION ->
                    address.zip(
                            locals(cells.text(Cell.LOCALS)),
                            (start, locals) ->
                                    new Procedure(
                                            start,
                                            namespace,
                                            name,
                                            cells.text(Cell.PROTOTYPE),
                                            comment,
                                            locals));
            case LABEL ->
                    address.zip(
                            Result.of(name, new Fault.Refused("label row names no label")),
                            (start, label) -> new Label(start, namespace, label, comment));
        };
    }

    private static Result<List<Local>> locals(Optional<String> cell) {
        return Result.all(
                cell.stream()
                        .flatMap(text -> Arrays.stream(text.split(";")))
                        .filter(Predicate.not(String::isBlank))
                        .map(Row::local));
    }
}
