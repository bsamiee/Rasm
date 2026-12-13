package annotation;

import module java.base;

import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SymbolUtilities;

import headless.Fault;
import headless.Result;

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
        public Stream<Local.Removal> removals() {
            return org.apache.commons.lang3.stream.Streams.instancesOf(Local.Removal.class, locals);
        }

        public Stream<Local.Rename> renames() {
            return org.apache.commons.lang3.stream.Streams.instancesOf(Local.Rename.class, locals);
        }
    }

    record Label(Address address, Optional<String> namespace, String name, Optional<String> comment)
            implements Row {}

    enum Kind {
        FUNCTION,
        LABEL
    }

    // --- [PARSING]

    static String form() {
        return """
        <rows>...
        row: <address> <namespace> <name> <prototype> <comment> <locals> <kind> by tab
        local: <local>=<name>[:<type>] | <local>= | re:<regex>=
        kind: %s\
        """
                .formatted(
                        Arrays.stream(Kind.values())
                                .map(kind -> kind.name().toLowerCase(Locale.ROOT))
                                .collect(Collectors.joining(" | ")));
    }

    static Stream<Result<Row>> read(Path file, Program program) {
        return switch (Result.<List<String>>attempt(() -> Files.readAllLines(file), IOException.class)) {
            case Result.Success(var lines) ->
                    Streams.mapWithIndex(
                                    lines.stream(),
                                    (text, index) ->
                                            text.isBlank() || text.startsWith("#")
                                                    ? Stream.<Result<Row>>empty()
                                                    : Stream.of(
                                                            parse(text, program)
                                                                    .mapFaults(fault ->
                                                                            new Fault.AtLine(
                                                                                    file, index + 1, fault))))
                            .flatMap(Function.identity());
            case Result.Failure(var faults) ->
                    Stream.of(
                            new Result.Failure<Row>(faults)
                                    .mapFaults(fault -> new Fault.Within("Rows file", file, fault)));
        };
    }

    private static Result<Row> parse(String text, Program program) {
        List<String> raw = Arrays.stream(text.split("\t", -1)).map(String::strip).toList();
        List<Optional<String>> cells =
                IntStream.range(0, 7)
                        .mapToObj(index ->
                                raw.stream()
                                        .skip(index)
                                        .findFirst()
                                        .filter(cell -> !cell.isEmpty() && !"-".equals(cell)))
                        .toList();
        Optional<String> namespace = symbol(cells.get(1));
        Optional<String> name = symbol(cells.get(2));
        Result<Address> address =
                Result.ofNullable(
                        program.getAddressFactory().getAddress(raw.getFirst()),
                        () -> new Fault.Invalid("Address", raw.getFirst(), "names no address"));
        String kind = cells.get(6).orElseGet(Kind.FUNCTION::name);
        return Result.ofNullable(
                        EnumUtils.getEnumIgnoreCase(Kind.class, kind),
                        () -> new Fault.Invalid("Kind", kind, "names no kind"))
                .flatMap(known ->
                        switch (known) {
                            case FUNCTION ->
                                    address.zip(
                                            Result.all(
                                                    cells.get(5).stream()
                                                            .flatMap(locals -> Arrays.stream(locals.split(";")))
                                                            .filter(Predicate.not(String::isBlank))
                                                            .map(Local::of)),
                                            (start, locals) ->
                                                    new Procedure(
                                                            start,
                                                            namespace,
                                                            name,
                                                            cells.get(3),
                                                            cells.get(4),
                                                            locals));
                            case LABEL ->
                                    address.zip(
                                            Result.of(name, () -> new Fault.Refused("label row names no label")),
                                            (start, label) ->
                                                    new Label(start, namespace, label, cells.get(4)));
                        });
    }

    private static Optional<String> symbol(Optional<String> cell) {
        return cell.map(text ->
                SymbolUtilities.replaceInvalidChars(text, SymbolUtilities.USE_UNDERSCORES));
    }
}
