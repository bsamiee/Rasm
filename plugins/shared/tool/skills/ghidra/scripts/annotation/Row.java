package annotation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SymbolUtilities;

import headless.Result;

import org.apache.commons.lang3.EnumUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Row(
        Address address,
        Optional<String> namespace,
        Optional<String> name,
        Optional<String> prototype,
        Optional<String> comment,
        List<Local> locals,
        Row.Kind kind) {
    public enum Kind {
        FUNCTION,
        LABEL
    }

    public static String form() {
        return """
        <report> <rows>...
        row: <address> <namespace> <name> <prototype> <comment> <locals> <kind> by tab
        local: <local>=<name>[:<type>] | <local>= | re:<regex>=
        kind: %s\
        """
                .formatted(
                        Arrays.stream(Kind.values())
                                .map(kind -> kind.name().toLowerCase(Locale.ROOT))
                                .collect(Collectors.joining(" | ")));
    }

    // --- [PARSING]

    public static Stream<Result<Row>> read(Path file, Program program) {
        try {
            List<String> lines = Files.readAllLines(file);
            return IntStream.range(0, lines.size())
                    .filter(index ->
                            !lines.get(index).isBlank() && !lines.get(index).startsWith("#"))
                    .mapToObj(index -> parse(file + ":" + (index + 1), lines.get(index), program));
        } catch (IOException exception) {
            return Stream.of(
                    new Result.Failure<>(
                            "Rows file `%s` is unreadable, %s"
                                    .formatted(file, Result.cause(exception))));
        }
    }

    private static Result<Row> parse(String at, String line, Program program) {
        List<String> cells = Arrays.stream(line.split("\t", -1)).map(String::strip).toList();
        IntFunction<Optional<String>> cell =
                index ->
                        cells.stream()
                                .skip(index)
                                .findFirst()
                                .filter(text -> !text.isEmpty() && !"-".equals(text));
        IntFunction<Optional<String>> symbol =
                index ->
                        cell.apply(index)
                                .map(text ->
                                        SymbolUtilities.replaceInvalidChars(
                                                text, SymbolUtilities.USE_UNDERSCORES));
        Result<Address> address =
                switch (program.getAddressFactory().getAddress(cells.getFirst())) {
                    case null ->
                            new Result.Failure<>(
                                    "%s `%s` names no address".formatted(at, cells.getFirst()));
                    case Address start -> new Result.Success<>(start);
                };
        String named = cell.apply(6).orElseGet(Kind.FUNCTION::name);
        Result<Kind> kind =
                switch (EnumUtils.getEnumIgnoreCase(Kind.class, named)) {
                    case null -> new Result.Failure<>("%s `%s` names no kind".formatted(at, named));
                    case Kind known -> new Result.Success<>(known);
                };
        Result<List<Local>> locals =
                Result.all(
                        cell.apply(5).stream()
                                .flatMap(text -> Arrays.stream(text.split(";")))
                                .filter(Predicate.not(String::isBlank))
                                .map(entry -> Local.of(at, entry)));
        return address.zip(
                        kind,
                        (start, known) ->
                                (Function<List<Local>, Row>)
                                        parsed ->
                                                new Row(
                                                        start,
                                                        symbol.apply(1),
                                                        symbol.apply(2),
                                                        cell.apply(3),
                                                        cell.apply(4),
                                                        parsed,
                                                        known))
                .zip(locals, Function::apply);
    }

    // --- [LOCALS]

    public <T extends Local> Stream<T> locals(Class<T> type) {
        return locals.stream()
                .flatMap(local ->
                        type.isInstance(local) ? Stream.of(type.cast(local)) : Stream.empty());
    }
}
