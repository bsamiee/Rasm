package decompiler;

import module java.base;

import ghidra.app.decompiler.DecompileOptions;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.decompiler.parallel.DecompilerCallback;
import ghidra.app.decompiler.parallel.ParallelDecompiler;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.util.task.TaskMonitor;

import headless.Result;
import headless.Setting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Decompilation {
    private Decompilation() {}

    // --- [RUNS]

    public static <T> SequencedMap<Function, Result<T>> run(
            Program program,
            List<Function> functions,
            Map<Setting, Integer> settings,
            java.util.function.Function<DecompileResults, T> reader,
            TaskMonitor monitor)
            throws Exception {
        int timeout = Setting.TIMEOUT.read(settings);
        var options = new DecompileOptions();
        options.grabFromProgram(program);
        options.setMaxPayloadMBytes(Setting.PAYLOAD.read(settings));
        var callback =
                new DecompilerCallback<Map.Entry<Function, Result<T>>>(
                        program,
                        decompiler -> {
                            decompiler.setOptions(options);
                            if (!decompiler.openProgram(program)) {
                                throw new IllegalStateException(
                                        "Decompiler failed to open %s, %s"
                                                .formatted(
                                                        program.getName(),
                                                        decompiler.getLastMessage()));
                            }
                        }) {
                    @Override
                    public Map.Entry<Function, Result<T>> process(
                            DecompileResults results, TaskMonitor taskMonitor) {
                        return Map.entry(
                                results.getFunction(),
                                results.decompileCompleted()
                                        ? new Result.Success<>(reader.apply(results))
                                        : new Result.Failure<>(
                                                results.isTimedOut()
                                                        ? "Decompile timed out after %s s"
                                                                .formatted(timeout)
                                                        : results.getErrorMessage().strip()));
                    }
                };
        callback.setTimeout(timeout);
        Map<Function, Result<T>> completed = new ConcurrentHashMap<>();
        try {
            ParallelDecompiler.decompileFunctions(
                    callback,
                    program,
                    functions.iterator(),
                    entry -> completed.put(entry.getKey(), entry.getValue()),
                    monitor);
        } finally {
            callback.dispose();
        }
        monitor.checkCancelled();
        return functions.stream()
                .collect(
                        LinkedHashMap::new,
                        (outcomes, function) ->
                                outcomes.put(
                                        function,
                                        completed.getOrDefault(
                                                function,
                                                new Result.Failure<>(
                                                        "Decompiler returned no result"))),
                        Map::putAll);
    }
}
