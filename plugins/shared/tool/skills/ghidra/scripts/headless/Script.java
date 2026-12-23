package headless;

import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.util.task.TaskMonitor;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class Script extends GhidraScript {

    // --- [EXECUTION]

    public static final ScopedValue<TaskMonitor> MONITOR = ScopedValue.newInstance();

    @Override
    protected final void run() throws Exception {
        println(ScopedValue.where(MONITOR, monitor).call(this::body));
    }

    protected abstract String body() throws Exception;

    // --- [OPERANDS]

    protected abstract String form();

    protected final <T> T value(Result<T> result) {
        return switch (result) {
            case Result.Success(var value) -> value;
            case Result.Failure(var faults) -> {
                var usage = new Fault.Refused("usage: %s %s".formatted(getScriptName(), form()));
                throw new Result.Refusal(Stream.concat(faults.stream(), Stream.of(usage)).toList());
            }
        };
    }

    protected final <T> List<T> nonEmpty(List<T> values, String noun) {
        return value(
                Result.cond(
                        !values.isEmpty(), values, new Fault.Refused("Arguments name no " + noun)));
    }

    protected final void none(List<String> operands) {
        value(
                Result.all(
                        operands.stream()
                                .<Result<String>>map(text ->
                                        new Result.Failure<>(
                                                new Fault.Invalid(
                                                        "Argument",
                                                        text,
                                                        "matches no usage form")))));
    }
}
