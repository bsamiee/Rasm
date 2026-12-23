package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.util.NumericUtilities;

import headless.Fault;

// --- [TYPES] ---------------------------------------------------------------------------

public record Trace(
        String id,
        Trace.Stop stop,
        Address counter,
        Map<Register, BigInteger> results,
        Map<Address, byte[]> reads,
        Recorder.Activity activity) {

    // --- [STOPS]

    public sealed interface Stop {
        record Returned() implements Stop {}

        record Exhausted() implements Stop {}

        record Faulted(Fault fault) implements Stop {}
    }

    // --- [ROWS]

    public enum Column {
        RUNS,
        CALLS,
        READS,
        EXECUTED,
        UNINITIALIZED,
        USEROPS
    }

    public Stream<String> rows(Column column) {
        Stream<String> cells =
                switch (column) {
                    case RUNS -> Stream.of(run());
                    case CALLS ->
                            activity.calls().stream()
                                    .map(call ->
                                            "%s %s from %s"
                                                    .formatted(
                                                            call.step(), call.stub(), call.from()));
                    case READS ->
                            reads.entrySet().stream()
                                    .map(read ->
                                            read.getKey()
                                                    + " "
                                                    + NumericUtilities.convertBytesToString(
                                                            read.getValue()));
                    case EXECUTED -> activity.executed().stream().map(Object::toString);
                    case UNINITIALIZED -> activity.uninitialized().stream().map(Object::toString);
                    case USEROPS ->
                            activity.userops().entrySet().stream()
                                    .map(userop ->
                                            "%s count=%s"
                                                    .formatted(
                                                            userop.getElement(),
                                                            userop.getCount()));
                };
        return cells.map(row -> id + " " + row);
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
                        Stream.of(outcome),
                        results.entrySet().stream()
                                .map(result ->
                                        "%s=0x%s"
                                                .formatted(
                                                        result.getKey().getName(),
                                                        result.getValue().toString(16))))
                .collect(Collectors.joining(" "));
    }
}
