package decompilation;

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

    private static Result<DecompileOptions> open(Program program, DecompileOptions options)
            throws Exception {
        var probe = new DecompInterface();
        try (AutoCloseable _ = probe::dispose) {
            probe.setOptions(options);
            return Result.cond(
                    probe.openProgram(program),
                    options,
                    new Fault.Within(
                            "Decompiler for",
                            program.getName(),
                            new Fault.Refused(
                                    StringUtils.defaultIfBlank(
                                            probe.getLastMessage(),
                                            "refused the program without a message"))));
        }
    }

    private static Fault fault(DecompileResults results, DecompileOptions options) {
        return results.isTimedOut()
                ? new Fault.Exceeded("Decompile", options.getDefaultTimeout(), "seconds")
                : new Fault.Refused(
                        StringUtils.defaultIfBlank(
                                results.getErrorMessage(), "stopped without a message"));
    }

    // --- [RUNS]

    private record Decompiled<T>(Address entry, Result<T> result) {}

    public static <T> Result.Parts<T> run(
            Program program,
            Map<Function, String> subjects,
            Limits limits,
            java.util.function.Function<DecompileResults, T> reader)
            throws Exception {
        return switch (open(program, limits.options(program))) {
            case Result.Success(var options) -> decompile(program, subjects, options, reader);
            case Result.Failure(var faults) -> new Result.Parts<>(List.of(), faults);
        };
    }

    private static <T> Result.Parts<T> decompile(
            Program program,
            Map<Function, String> subjects,
            DecompileOptions options,
            java.util.function.Function<DecompileResults, T> reader)
            throws Exception {
        var callback =
                new DecompilerCallback<Decompiled<T>>(
                        program, decompiler -> decompiler.setOptions(options)) {
                    @Override
                    public Decompiled<T> process(DecompileResults results, TaskMonitor monitor) {
                        Function function = results.getFunction();
                        Address entry = function.getEntryPoint();
                        return new Decompiled<>(
                                entry,
                                results.decompileCompleted()
                                        ? new Result.Success<>(reader.apply(results))
                                        : new Result.Failure<>(
                                                new Fault.AtAddress(
                                                        entry,
                                                        subjects.get(function),
                                                        fault(results, options))));
                    }
                };
        callback.setTimeout(options.getDefaultTimeout());
        try (AutoCloseable _ = callback::dispose) {
            List<Decompiled<T>> decompiled =
                    ParallelDecompiler.decompileFunctions(
                            callback, subjects.keySet(), Script.MONITOR.get());
            Script.MONITOR.get().checkCancelled();
            return Result.partition(
                    decompiled.stream()
                            .sorted(Comparator.comparing(Decompiled::entry))
                            .map(Decompiled::result));
        }
    }
}
