package emulation;

import module java.base;

import ghidra.program.model.address.Address;

// --- [MODELS] --------------------------------------------------------------------------

public record Trace(
        String run,
        List<String> calls,
        List<String> reads,
        List<String> executed,
        List<String> uninitialized,
        List<String> userops) {

    // --- [OUTCOMES]

    public enum Stop {
        RETURNED,
        EXHAUSTED,
        FAULTED
    }

    public record Outcome(Stop stop, long steps, Address counter, Optional<String> cause) {
        String text() {
            return Stream.concat(
                            Stream.of(
                                    "%s steps=%s pc=%s"
                                            .formatted(
                                                    stop.name().toLowerCase(Locale.ROOT),
                                                    steps,
                                                    counter)),
                            cause.stream())
                    .collect(Collectors.joining(": "));
        }
    }

    // --- [SECTIONS]

    public enum Column {
        RUNS,
        CALLS,
        READS,
        EXECUTED,
        UNINITIALIZED,
        USEROPS;

        public List<String> of(Trace trace) {
            return switch (this) {
                case RUNS -> List.of(trace.run());
                case CALLS -> trace.calls();
                case READS -> trace.reads();
                case EXECUTED -> trace.executed();
                case UNINITIALIZED -> trace.uninitialized();
                case USEROPS -> trace.userops();
            };
        }
    }
}
