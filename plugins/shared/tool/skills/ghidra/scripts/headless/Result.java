package headless;

import module java.base;

import org.apache.commons.lang3.exception.ExceptionUtils;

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

    @FunctionalInterface
    interface Combine3<A, B, C, R> {
        R apply(A a, B b, C c);
    }

    @FunctionalInterface
    interface Combine4<A, B, C, D, R> {
        R apply(A a, B b, C c, D d);
    }

    // --- [CONSTRUCTORS]

    static <T> Result<T> ofNullable(T value, Supplier<? extends Fault> absent) {
        return value == null ? new Failure<>(absent.get()) : new Success<>(value);
    }

    static <T> Result<T> of(Optional<? extends T> value, Supplier<? extends Fault> absent) {
        return ofNullable(value.orElse(null), absent);
    }

    static <T> Result<T> cond(
            boolean test, Supplier<? extends T> value, Supplier<? extends Fault> fault) {
        return test ? new Success<>(value.get()) : new Failure<>(fault.get());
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

    static <T> Result<List<T>> all(Stream<? extends Result<T>> results) {
        return results.collect(
                Collectors.teeing(
                        Collectors.flatMapping(Result::values, Collectors.toUnmodifiableList()),
                        Collectors.flatMapping(Result::faults, Collectors.toUnmodifiableList()),
                        (values, faults) ->
                                faults.isEmpty() ? new Success<>(values) : new Failure<>(faults)));
    }

    static <A, B, C, R> Result<R> zip(
            Result<A> a,
            Result<B> b,
            Result<C> c,
            Combine3<? super A, ? super B, ? super C, ? extends R> combine) {
        return a.<B, Function<C, R>>zip(b, (x, y) -> z -> combine.apply(x, y, z))
                .zip(c, Function::apply);
    }

    static <A, B, C, D, R> Result<R> zip(
            Result<A> a,
            Result<B> b,
            Result<C> c,
            Result<D> d,
            Combine4<? super A, ? super B, ? super C, ? super D, ? extends R> combine) {
        return Result.<A, B, C, Function<D, R>>zip(
                        a, b, c, (x, y, z) -> w -> combine.apply(x, y, z, w))
                .zip(d, Function::apply);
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

    // --- [PROJECTIONS]

    default Stream<T> values() {
        return switch (this) {
            case Success(var value) -> Stream.of(value);
            case Failure<T> _ -> Stream.empty();
        };
    }

    default Stream<Fault> faults() {
        return switch (this) {
            case Success<T> _ -> Stream.empty();
            case Failure(var faults) -> faults.stream();
        };
    }
}
