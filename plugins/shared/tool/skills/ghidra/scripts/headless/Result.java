package headless;

import module java.base;

import org.apache.commons.lang3.exception.ExceptionUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed interface Result<T> {

    // --- [VARIANTS]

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

    // --- [OUTPUTS]

    record Parts<T>(List<T> values, List<Fault> faults) {}

    record Outcome<E extends Enum<E>>(E status, String row) {}

    // --- [REFUSALS]

    final class Refusal extends IllegalArgumentException {
        @Serial private static final long serialVersionUID = 1L;

        private final transient List<Fault> faults;

        public Refusal(List<Fault> faults) {
            super(faults.stream().map(Fault::text).collect(Collectors.joining("\n")));
            this.faults = List.copyOf(faults);
        }
    }

    default T orThrow() {
        return switch (this) {
            case Success(var value) -> value;
            case Failure(var faults) -> throw new Refusal(faults);
        };
    }

    // --- [CONSTRUCTION]

    static <T> Result<T> of(Optional<T> value, Fault absent) {
        return value.<Result<T>>map(Success::new).orElseGet(() -> new Failure<>(absent));
    }

    static <T> Result<T> ofNullable(T value, Fault absent) {
        return of(Optional.ofNullable(value), absent);
    }

    static <T> Result<T> cond(boolean test, T value, Fault fault) {
        return test ? new Success<>(value) : new Failure<>(fault);
    }

    static <T> Result<T> attempt(Callable<? extends T> call, Class<?>... expected) {
        try {
            return new Success<>(call.call());
        } catch (Refusal refusal) {
            return new Failure<>(refusal.faults);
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
                        Collectors.flatMapping(
                                result -> result.faults().stream(),
                                Collectors.toUnmodifiableList()),
                        Parts::new));
    }

    static <T> Result<T> unless(Stream<Fault> faults, Supplier<? extends T> value) {
        List<Fault> found = faults.toList();
        return found.isEmpty() ? new Success<>(value.get()) : new Failure<>(found);
    }

    static <T> Result<List<T>> all(Stream<Result<T>> results) {
        Parts<T> parts = partition(results);
        return unless(parts.faults().stream(), parts::values);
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
                    new Failure<>(Stream.concat(faults.stream(), other.faults().stream()).toList());
        };
    }

    // --- [PROJECTIONS]

    default Stream<T> values() {
        return this instanceof Success(var value) ? Stream.of(value) : Stream.empty();
    }

    default List<Fault> faults() {
        return List.of();
    }
}
