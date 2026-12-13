package server;

import module java.base;

import headless.Fault;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Reply {
    record Ok(Duration elapsed, Optional<String> saved) implements Reply {}

    record Failed(Duration elapsed, List<Fault> faults) implements Reply {}

    record Cancelled(Duration elapsed) implements Reply {}

    // --- [TEXT]

    default String text() {
        Stream<String> words =
                switch (this) {
                    case Ok(var elapsed, var saved) ->
                            Stream.concat(
                                    Stream.of("ok", seconds(elapsed)),
                                    saved.stream().map("saved "::concat));
                    case Failed(var elapsed, var faults) ->
                            Stream.of(
                                    "failed",
                                    seconds(elapsed),
                                    faults.stream().map(Fault::text).collect(Collectors.joining("; ")));
                    case Cancelled(var elapsed) -> Stream.of("cancelled", seconds(elapsed));
                };
        return words.collect(Collectors.joining(" ", "", "\n"));
    }

    private static String seconds(Duration elapsed) {
        return BigDecimal.valueOf(elapsed.toNanos(), 9).toPlainString() + "s";
    }
}
