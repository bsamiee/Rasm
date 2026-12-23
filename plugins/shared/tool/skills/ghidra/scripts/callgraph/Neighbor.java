package callgraph;

import module java.base;

import com.google.common.collect.Streams;

import ghidra.program.model.listing.Function;

// --- [TYPES] ---------------------------------------------------------------------------

public record Neighbor(Function function, Neighbor.Role role) {

    // --- [ROLES]

    public sealed interface Role {
        record Seed() implements Role {}

        record Reached(Direction direction, long depth) implements Role {}

        default String text() {
            return switch (this) {
                case Seed _ -> "seed";
                case Reached(var direction, long depth) ->
                        direction.name().toLowerCase(Locale.ROOT) + ":" + depth;
            };
        }
    }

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
        List<Neighbor> origin =
                seeds.stream().map(seed -> new Neighbor(seed, new Role.Seed())).toList();
        List<Neighbor> called = expand(origin, seeds, Direction.CALLEE, callees);
        return expand(called, seeds, Direction.CALLER, callers);
    }

    private static List<Neighbor> expand(
            List<Neighbor> claimed, List<Function> seeds, Direction direction, int depth) {
        Set<Function> seen =
                claimed.stream()
                        .map(Neighbor::function)
                        .collect(Collectors.toCollection(HashSet::new));
        Stream<List<Function>> levels =
                Stream.iterate(
                        seeds,
                        Predicate.not(List::isEmpty),
                        level ->
                                level.stream()
                                        .flatMap(direction::of)
                                        .filter(seen::add)
                                        .filter(Functions::isDecompilable)
                                        .sorted(Functions.BY_ENTRY)
                                        .toList());
        Stream<Neighbor> reached =
                Streams.mapWithIndex(
                                levels.limit(depth + 1L),
                                (level, index) ->
                                        level.stream()
                                                .map(function ->
                                                        new Neighbor(
                                                                function,
                                                                new Role.Reached(
                                                                        direction, index))))
                        .skip(1)
                        .flatMap(UnaryOperator.identity());
        return Stream.concat(claimed.stream(), reached).toList();
    }
}
