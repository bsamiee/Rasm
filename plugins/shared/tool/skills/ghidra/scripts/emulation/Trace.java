package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.util.NumericUtilities;

import headless.Fault;

// --- [MODELS] --------------------------------------------------------------------------

public record Trace(
        String id,
        Trace.Stop stop,
        Address counter,
        Map<Register, BigInteger> results,
        Map<Address, byte[]> reads,
        Recorder.Activity activity) {
    public sealed interface Stop {
        record Returned() implements Stop {}

        record Exhausted() implements Stop {}

        record Faulted(Fault fault) implements Stop {}
    }

    // --- [SECTIONS]

    public enum Column {
        RUNS,
        CALLS,
        READS,
        EXECUTED,
        UNINITIALIZED,
        USEROPS
    }

    public Stream<String> rows(Column column) {
        return switch (column) {
            case RUNS -> Stream.of(run());
            case CALLS ->
                    activity.calls().stream()
                            .map(call ->
                                    "%s %s %s from %s"
                                            .formatted(id, call.step(), call.stub(), call.from()));
            case READS ->
                    reads.entrySet().stream()
                            .map(read ->
                                    "%s %s %s"
                                            .formatted(
                                                    id,
                                                    read.getKey(),
                                                    NumericUtilities.convertBytesToString(
                                                            read.getValue())));
            case EXECUTED -> activity.executed().stream().map(range -> id + " " + range);
            case UNINITIALIZED -> activity.uninitialized().stream().map(range -> id + " " + range);
            case USEROPS ->
                    activity.userops().entrySet().stream()
                            .map(userop ->
                                    "%s %s count=%s"
                                            .formatted(id, userop.getElement(), userop.getCount()));
        };
    }

    private String run() {
        String where = "steps=%s pc=%s".formatted(activity.steps(), counter);
        String outcome =
                switch (stop) {
                    case Stop.Returned _ -> "returned " + where;
                    case Stop.Exhausted _ -> "exhausted " + where;
                    case Stop.Faulted(var fault) -> "faulted %s: %s".formatted(where, fault.text());
                };
        return Stream.concat(
                        Stream.of(id, outcome),
                        results.entrySet().stream()
                                .map(result ->
                                        "%s=%#x"
                                                .formatted(
                                                        result.getKey().getName(),
                                                        result.getValue())))
                .collect(Collectors.joining(" "));
    }
}
