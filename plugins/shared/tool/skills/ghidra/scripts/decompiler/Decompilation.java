package decompiler;

import module java.base;

import ghidra.app.decompiler.DecompInterface;
import ghidra.app.decompiler.DecompileOptions;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.decompiler.parallel.DecompilerCallback;
import ghidra.app.decompiler.parallel.ParallelDecompiler;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.util.task.TaskMonitor;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.StringUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Decompilation {
    private Decompilation() {}

    // --- [OPTIONS]

    public record Limits(Optional<Integer> timeout, Optional<Integer> payload) {
        public static final Limits STORED = new Limits(Optional.empty(), Optional.empty());

        private DecompileOptions options(Program program) {
            var options = new DecompileOptions();
            options.grabFromProgram(program);
            timeout.ifPresent(options::setDefaultTimeout);
            payload.ifPresent(options::setMaxPayloadMBytes);
            return options;
        }
    }

    private static Result<Program> open(Program program, DecompileOptions options) {
        var probe = new DecompInterface();
        try {
            probe.setOptions(options);
            return Result.cond(
                    probe.openProgram(program),
                    () -> program,
                    new Fault.Within(
                            "Decompiler for",
                            program.getName(),
                            new Fault.Refused(StringUtils.stripToEmpty(probe.getLastMessage()))));
        } finally {
            probe.dispose();
        }
    }

    // --- [RUNS]

    private record Decompiled<T>(Address entry, Result<T> result) {}

    public static <T> Result.Parts<T> run(
            Program program,
            Map<Function, String> subjects,
            Limits limits,
            java.util.function.Function<DecompileResults, T> reader)
            throws Exception {
        DecompileOptions options = limits.options(program);
        if (open(program, options) instanceof Result.Failure(var faults)) {
            return new Result.Parts<>(List.of(), faults);
        }
        var callback =
                new DecompilerCallback<Decompiled<T>>(
                        program, decompiler -> decompiler.setOptions(options)) {
                    @Override
                    public Decompiled<T> process(DecompileResults results, TaskMonitor monitor) {
                        Function function = results.getFunction();
                        Address entry = function.getEntryPoint();
                        Fault fault =
                                results.isTimedOut()
                                        ? new Fault.Exceeded(
                                                "Decompile", options.getDefaultTimeout(), "seconds")
                                        : new Fault.Refused(
                                                StringUtils.stripToEmpty(
                                                        results.getErrorMessage()));
                        return new Decompiled<>(
                                entry,
                                Result.cond(
                                        results.decompileCompleted(),
                                        () -> reader.apply(results),
                                        new Fault.AtAddress(entry, subjects.get(function), fault)));
                    }
                };
        callback.setTimeout(options.getDefaultTimeout());
        try {
            List<Decompiled<T>> decompiled =
                    ParallelDecompiler.decompileFunctions(
                            callback, subjects.keySet(), Script.MONITOR.get());
            Script.MONITOR.get().checkCancelled();
            return Result.partition(
                    decompiled.stream()
                            .sorted(Comparator.comparing(Decompiled::entry))
                            .map(Decompiled::result));
        } finally {
            callback.dispose();
        }
    }
}
