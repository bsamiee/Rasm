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

    // --- [CONSTRUCTION]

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

    // --- [RUNS]

    private record Decompiled<T>(Address entry, Result<T> result) {}

    public static <T> Result.Parts<T> run(
            Program program,
            Map<Function, String> subjects,
            Limits limits,
            java.util.function.Function<DecompileResults, T> reader)
            throws Exception {
        DecompileOptions options = limits.options(program);
        var probe = new DecompInterface();
        try (AutoCloseable _ = probe::dispose) {
            probe.setOptions(options);
            if (!probe.openProgram(program)) {
                String detail =
                        StringUtils.defaultIfBlank(
                                probe.getLastMessage(), "refused the program without a message");
                var fault =
                        new Fault.Within(
                                "Decompiler for", program.getName(), new Fault.Refused(detail));
                return new Result.Parts<>(List.of(), List.of(fault));
            }
        }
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

    private static Fault fault(DecompileResults results, DecompileOptions options) {
        return results.isTimedOut()
                ? new Fault.Exceeded("Decompile", options.getDefaultTimeout(), "seconds")
                : new Fault.Refused(
                        StringUtils.defaultIfBlank(
                                results.getErrorMessage(), "stopped without a message"));
    }
}
