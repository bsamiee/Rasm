package callgraph;

import module java.base;

import com.google.common.collect.Streams;

import ghidra.program.model.listing.Function;
import ghidra.util.task.TaskMonitor;

// --- [MODELS] --------------------------------------------------------------------------

public record Neighbor(Function function, String role) {

    // --- [DIRECTIONS]

    enum Direction {
        CALLEE,
        CALLER;

        Stream<Function> of(Function function, TaskMonitor monitor) {
            return switch (this) {
                case CALLEE -> Functions.callees(function, monitor);
                case CALLER -> Functions.callers(function, monitor);
            };
        }

        String role(long depth) {
            return name().toLowerCase(Locale.ROOT) + ":" + depth;
        }
    }

    // --- [NEIGHBORHOODS]

    public static List<Neighbor> around(
            List<Function> seeds, int callees, int callers, TaskMonitor monitor) {
        Set<Function> seen = new HashSet<>(seeds);
        return Stream.of(
                        seeds.stream().map(seed -> new Neighbor(seed, "seed")),
                        expand(seeds, Direction.CALLEE, callees, seen, monitor),
                        expand(seeds, Direction.CALLER, callers, seen, monitor))
                .flatMap(stream -> stream)
                .toList();
    }

    private static Stream<Neighbor> expand(
            List<Function> seeds,
            Direction direction,
            int depth,
            Set<Function> seen,
            TaskMonitor monitor) {
        return Streams.mapWithIndex(
                        Stream.iterate(
                                        seeds,
                                        Predicate.not(List::isEmpty),
                                        frontier ->
                                                frontier.stream()
                                                        .flatMap(
                                                                each -> direction.of(each, monitor))
                                                        .filter(seen::add)
                                                        .filter(Functions::isDecompilable)
                                                        .sorted(Functions.BY_ENTRY)
                                                        .toList())
                                .limit(depth + 1L),
                        (frontier, level) ->
                                frontier.stream()
                                        .map(each -> new Neighbor(each, direction.role(level))))
                .skip(1)
                .flatMap(stream -> stream);
    }
}
