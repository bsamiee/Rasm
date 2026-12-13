package server;

import module java.base;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Reply {
    record Ok(Duration elapsed, Optional<String> saved) implements Reply {}

    record Failed(Duration elapsed, String cause) implements Reply {}

    // --- [TEXT]

    default String text() {
        return switch (this) {
            case Ok(var elapsed, var saved) ->
                    Stream.concat(
                                    Stream.of("ok", seconds(elapsed)),
                                    saved.stream().map("saved "::concat))
                            .collect(Collectors.joining(" ", "", "\n"));
            case Failed(var elapsed, var cause) ->
                    "failed %s %s\n".formatted(seconds(elapsed), cause);
        };
    }

    private static String seconds(Duration elapsed) {
        return BigDecimal.valueOf(elapsed.toNanos(), 9).toPlainString() + "s";
    }
}
