package callgraph;

import module java.base;

import com.google.common.collect.Streams;

import ghidra.program.model.listing.Function;

// --- [MODELS] --------------------------------------------------------------------------

public record Neighbor(Function function, Neighbor.Role role) {
    public sealed interface Role {
        record Seed() implements Role {}

        record Reached(Direction direction, long depth) implements Role {}

        default String text() {
            return switch (this) {
                case Seed _ -> "seed";
                case Reached(var direction, var depth) ->
                        direction.name().toLowerCase(Locale.ROOT) + ":" + depth;
            };
        }
    }

    // --- [DIRECTIONS]

    public enum Direction {
        CALLEE,
        CALLER;

        Stream<Function> of(Function function) {
            return switch (this) {
                case CALLEE -> Functions.callees(function);
                case CALLER -> Functions.callers(function);
            };
        }
    }

    // --- [NEIGHBORHOODS]

    public static List<Neighbor> around(List<Function> seeds, int callees, int callers) {
        Set<Function> seen = new HashSet<>(seeds);
        return Streams.concat(
                        seeds.stream().map(seed -> new Neighbor(seed, new Role.Seed())),
                        expand(seeds, Direction.CALLEE, callees, seen),
                        expand(seeds, Direction.CALLER, callers, seen))
                .toList();
    }

    private static Stream<Neighbor> expand(
            List<Function> seeds, Direction direction, int depth, Set<Function> seen) {
        return Streams.mapWithIndex(
                        Stream.iterate(
                                        seeds,
                                        Predicate.not(List::isEmpty),
                                        frontier ->
                                                frontier.stream()
                                                        .flatMap(direction::of)
                                                        .filter(seen::add)
                                                        .filter(Functions::isDecompilable)
                                                        .sorted(Functions.BY_ENTRY)
                                                        .toList())
                                .limit(depth + 1L),
                        (frontier, level) ->
                                frontier.stream()
                                        .map(each ->
                                                new Neighbor(each, new Role.Reached(direction, level)))
                                        .toList())
                .skip(1)
                .flatMap(List::stream);
    }
}
