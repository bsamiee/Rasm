package decompiler;

import module java.base;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;

import ghidra.app.decompiler.DecompInterface;
import ghidra.app.decompiler.DecompileOptions;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.decompiler.parallel.DecompilerCallback;
import ghidra.app.decompiler.parallel.ParallelDecompiler;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.util.task.TaskMonitor;

import headless.Fault;
import headless.Result;
import headless.Script;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Decompilation {
    private Decompilation() {}

    private record Decompiled<T>(Function function, Result<T> result) {}

    // --- [RUNS]

    public static <T> Result<ImmutableMap<Function, Result<T>>> run(
            Program program,
            List<Function> functions,
            Limits limits,
            java.util.function.Function<DecompileResults, T> reader)
            throws Exception {
        var options = new DecompileOptions();
        options.grabFromProgram(program);
        limits.apply(options);
        var probe = new DecompInterface();
        probe.setOptions(options);
        try {
            if (!probe.openProgram(program)) {
                return new Result.Failure<>(
                        new Fault.Invalid(
                                "Program",
                                program.getName(),
                                "does not open in the decompiler: " + probe.getLastMessage().strip()));
            }
        } finally {
            probe.dispose();
        }
        var callback =
                new DecompilerCallback<Decompiled<T>>(
                        program, decompiler -> decompiler.setOptions(options)) {
                    @Override
                    public Decompiled<T> process(DecompileResults results, TaskMonitor monitor) {
                        return new Decompiled<T>(
                                results.getFunction(),
                                results.decompileCompleted()
                                        ? new Result.Success<>(reader.apply(results))
                                        : new Result.Failure<>(
                                                new Fault.Refused(
                                                        results.isTimedOut()
                                                                ? "decompile timed out after %s s"
                                                                        .formatted(
                                                                                options.getDefaultTimeout())
                                                                : results.getErrorMessage().strip())));
                    }
                };
        callback.setTimeout(options.getDefaultTimeout());
        Map<Function, Result<T>> completed = new ConcurrentHashMap<>();
        try {
            ParallelDecompiler.decompileFunctions(
                    callback,
                    program,
                    functions.iterator(),
                    decompiled -> completed.put(decompiled.function(), decompiled.result()),
                    Script.MONITOR.get());
        } finally {
            callback.dispose();
        }
        Script.MONITOR.get().checkCancelled();
        return new Result.Success<>(
                Maps.toMap(
                        functions,
                        function ->
                                completed.getOrDefault(
                                        function,
                                        new Result.Failure<>(
                                                new Fault.Refused("decompiler returned no result")))));
    }
}
