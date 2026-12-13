package headless;

import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Program;
import ghidra.util.task.TaskMonitor;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class Script extends GhidraScript {
    public static final ScopedValue<TaskMonitor> MONITOR = ScopedValue.newInstance();

    @Override
    protected final void run() throws Exception {
        println(ScopedValue.where(MONITOR, monitor).call(this::body));
    }

    protected abstract String body() throws Exception;

    public static Result<Address> address(Program program, String text) {
        return Result.ofNullable(
                program.getAddressFactory().getAddress(text),
                new Fault.Invalid("Address", text, "does not parse"));
    }

    // --- [OPERANDS]

    protected String form() {
        return "";
    }

    protected final <T> T value(Result<T> result) {
        return switch (result) {
            case Result.Success(var value) -> value;
            case Result.Failure(var faults) -> {
                String usage = "usage: %s %s".formatted(getScriptName(), form());
                throw new IllegalArgumentException(
                        Stream.concat(faults.stream().map(Fault::text), Stream.of(usage))
                                .collect(Collectors.joining("\n")));
            }
        };
    }

    protected final <T> List<T> nonEmpty(List<T> values, String noun) {
        return value(
                Result.cond(
                        !values.isEmpty(),
                        () -> values,
                        new Fault.Refused("Arguments name no " + noun)));
    }

    protected final void none(List<String> operands) {
        if (!operands.isEmpty()) {
            List<Fault> faults =
                    operands.stream()
                            .<Fault>map(text ->
                                    new Fault.Invalid("Argument", text, "matches no usage form"))
                            .toList();
            value(new Result.Failure<>(faults));
        }
    }
}
