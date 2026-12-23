package annotation;

import module java.base;

import callgraph.Selection.Seed;

import com.google.common.collect.Maps;
import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SymbolUtilities;

import headless.Fault;
import headless.Result;

import org.apache.commons.lang3.EnumUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed interface Row {

    // --- [FIELDS]

    Pattern LOCAL_PATTERN =
            Pattern.compile(
                    "\\s*(?<local>(?<regex>re:)?(?<pattern>.*?))\\s*=\\s*(?<name>[^:=]*?)\\s*(?::\\s*(?<type>[^=]*?)\\s*)?");

    // --- [VARIANTS]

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

    Address address();

    Optional<String> namespace();

    // --- [LOCALS]

    sealed interface Local {}

    record Removal(String local, Predicate<String> matcher) implements Local {}

    record Rename(String local, String name, Optional<String> type) implements Local {
        String text() {
            return "%s -> %s".formatted(local, type.map(each -> name + ":" + each).orElse(name));
        }
    }

    private static Result<List<Local>> locals(Optional<String> cell) {
        return Result.all(
                cell.stream()
                        .flatMap(text -> Arrays.stream(text.split(";")))
                        .filter(Predicate.not(String::isBlank))
                        .map(Row::local));
    }

    private static Result<Local> local(String entry) {
        Matcher parts = LOCAL_PATTERN.matcher(entry);
        return Result.cond(
                        parts.matches(), parts, new Fault.Invalid("Local", entry, "holds no `=`"))
                .flatMap(Row::local);
    }

    private static Result<Local> local(MatchResult parts) {
        String local = parts.group("local");
        boolean regex = parts.group("regex") != null;
        return switch (parts.group("name")) {
            case "" ->
                    Result.attempt(
                                    () ->
                                            Pattern.compile(
                                                            parts.group("pattern"),
                                                            regex ? 0 : Pattern.LITERAL)
                                                    .asMatchPredicate(),
                                    PatternSyntaxException.class)
                            .<Local>map(matcher -> new Removal(local, matcher))
                            .mapFaults(fault -> new Fault.Within("Local", local, fault));
            case String _ when regex ->
                    new Result.Failure<>(
                            new Fault.Invalid(
                                    "Local",
                                    local,
                                    "renames by regex, which names no single local"));
            case String name ->
                    new Result.Success<>(
                            new Rename(
                                    local,
                                    name,
                                    Optional.ofNullable(parts.group("type"))
                                            .filter(Predicate.not(String::isEmpty))));
        };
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
                            .filter(cell -> !Set.of("", "-").contains(cell.getValue()))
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

    // --- [USAGE]

    static String form() {
        return """
        <rows>...
        row: %s by tab
        local: <local>=<name>[:<type>] | <local>= | re:<regex>=
        kind: %s\
        """
                .formatted(names(Cell.class, "<%s>", " "), names(Kind.class, "%s", " | "));
    }

    private static <E extends Enum<E>> String names(Class<E> cases, String form, String delimiter) {
        return Arrays.stream(cases.getEnumConstants())
                .map(each -> form.formatted(each.name().toLowerCase(Locale.ROOT)))
                .collect(Collectors.joining(delimiter));
    }

    // --- [PARSING]

    enum Kind {
        FUNCTION,
        LABEL;

        private Result<Row> row(Address start, Cells cells) {
            Optional<String> namespace = cells.symbol(Cell.NAMESPACE);
            Optional<String> name = cells.symbol(Cell.NAME);
            Optional<String> comment = cells.text(Cell.COMMENT);
            return switch (this) {
                case FUNCTION ->
                        locals(cells.text(Cell.LOCALS))
                                .map(locals ->
                                        new Procedure(
                                                start,
                                                namespace,
                                                name,
                                                cells.text(Cell.PROTOTYPE),
                                                comment,
                                                locals));
                case LABEL ->
                        Result.of(name, new Fault.Refused("label row names no label"))
                                .map(label -> new Label(start, namespace, label, comment));
            };
        }
    }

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
        record Start(Address address, Kind kind) {}
        String kind = cells.text(Cell.KIND).orElseGet(Kind.FUNCTION::name);
        return Seed.address(program, cells.text(Cell.ADDRESS).orElse("-"))
                .zip(
                        Result.ofNullable(
                                EnumUtils.getEnumIgnoreCase(Kind.class, kind),
                                new Fault.Invalid("Kind", kind, "names no kind")),
                        Start::new)
                .flatMap(start -> start.kind().row(start.address(), cells));
    }
}
