package headless;

import module java.base;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.Iterables;
import com.google.common.collect.Maps;

import org.apache.commons.lang3.exception.ExceptionUtils;
import org.apache.commons.lang3.function.TriFunction;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Result<T> {
    record Success<T>(T value) implements Result<T> {}

    record Failure<T>(List<Fault> faults) implements Result<T> {
        public Failure {
            faults = List.copyOf(faults);
            Objects.checkIndex(0, faults.size());
        }

        public Failure(Fault fault) {
            this(List.of(fault));
        }
    }

    record Parts<T>(List<T> values, List<Fault> faults) {}

    // --- [CONSTRUCTORS]

    static <T> Result<T> of(Optional<T> value, Fault absent) {
        return value.<Result<T>>map(Success::new).orElseGet(() -> new Failure<>(absent));
    }

    static <T> Result<T> ofNullable(T value, Fault absent) {
        return of(Optional.ofNullable(value), absent);
    }

    static <T> Result<T> cond(boolean test, Supplier<? extends T> value, Fault fault) {
        return test ? new Success<>(value.get()) : new Failure<>(fault);
    }

    @SafeVarargs
    static <T> Result<T> attempt(
            Callable<? extends T> call, Class<? extends Throwable>... expected) {
        try {
            return new Success<>(call.call());
        } catch (Throwable thrown) {
            return Arrays.stream(expected).anyMatch(type -> type.isInstance(thrown))
                    ? new Failure<>(new Fault.Thrown(thrown))
                    : ExceptionUtils.rethrow(thrown);
        }
    }

    // --- [COLLECTIONS]

    static <T> Parts<T> partition(Stream<Result<T>> results) {
        return results.collect(
                Collectors.teeing(
                        Collectors.flatMapping(Result::values, Collectors.toUnmodifiableList()),
                        Collectors.flatMapping(Result::faults, Collectors.toUnmodifiableList()),
                        Parts::new));
    }

    static <T> Result<List<T>> all(Stream<Result<T>> results) {
        Parts<T> parts = partition(results);
        return parts.faults().isEmpty()
                ? new Success<>(parts.values())
                : new Failure<>(parts.faults());
    }

    static <T, K, V> Result<Map<K, V>> keyed(
            String noun, Stream<T> items, Function<T, K> key, Function<T, V> value) {
        ImmutableListMultimap<K, V> grouped =
                items.collect(ImmutableListMultimap.toImmutableListMultimap(key, value));
        List<Fault> repeated =
                grouped.asMap().entrySet().stream()
                        .filter(entry -> entry.getValue().size() > 1)
                        .<Fault>map(entry -> new Fault.Invalid(noun, entry.getKey(), "repeats"))
                        .toList();
        return repeated.isEmpty()
                ? new Success<>(Maps.transformValues(grouped.asMap(), Iterables::getOnlyElement))
                : new Failure<>(repeated);
    }

    static <A, B> Result<Optional<B>> traverse(Optional<A> value, Function<A, Result<B>> mapper) {
        return value.map(each -> mapper.apply(each).<Optional<B>>map(Optional::of))
                .orElseGet(() -> new Success<>(Optional.empty()));
    }

    // --- [COMBINATORS]

    default <R> Result<R> flatMap(Function<? super T, ? extends Result<R>> mapper) {
        return switch (this) {
            case Success(var value) -> mapper.apply(value);
            case Failure(var faults) -> new Failure<>(faults);
        };
    }

    default <R> Result<R> map(Function<? super T, ? extends R> mapper) {
        return flatMap(value -> new Success<>(mapper.apply(value)));
    }

    default Result<T> mapFaults(UnaryOperator<Fault> mapper) {
        return switch (this) {
            case Success<T> success -> success;
            case Failure(var faults) -> new Failure<>(faults.stream().map(mapper).toList());
        };
    }

    default <U, R> Result<R> zip(
            Result<U> other, BiFunction<? super T, ? super U, ? extends R> combine) {
        return switch (this) {
            case Success(var value) -> other.map(each -> combine.apply(value, each));
            case Failure(var faults) ->
                    new Failure<>(Stream.concat(faults.stream(), other.faults()).toList());
        };
    }

    static <A, B, C, R> Result<R> zip(
            Result<A> a, Result<B> b, Result<C> c, TriFunction<A, B, C, R> combine) {
        return a.<B, Function<C, R>>zip(b, (x, y) -> z -> combine.apply(x, y, z))
                .zip(c, Function::apply);
    }

    // --- [PROJECTIONS]

    private Stream<T> values() {
        return switch (this) {
            case Success(var value) -> Stream.of(value);
            case Failure<T> _ -> Stream.empty();
        };
    }

    private Stream<Fault> faults() {
        return switch (this) {
            case Success<T> _ -> Stream.empty();
            case Failure(var faults) -> faults.stream();
        };
    }
}
