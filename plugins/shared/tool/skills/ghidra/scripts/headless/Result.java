package headless;

import module java.base;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Result<T> {
    record Success<T>(T value) implements Result<T> {}

    record Failure<T>(String cause) implements Result<T> {}

    // --- [COMBINATORS]

    default <R> Result<R> flatMap(Function<? super T, ? extends Result<R>> mapper) {
        return switch (this) {
            case Success(var value) -> mapper.apply(value);
            case Failure(var cause) -> new Failure<>(cause);
        };
    }

    default <R> Result<R> map(Function<? super T, ? extends R> mapper) {
        return flatMap(value -> new Success<>(mapper.apply(value)));
    }

    default <U, R> Result<R> zip(
            Result<U> other, BiFunction<? super T, ? super U, ? extends R> combine) {
        return switch (this) {
            case Success(var value) -> other.map(each -> combine.apply(value, each));
            case Failure(var cause) ->
                    new Failure<>(
                            Stream.concat(Stream.of(cause), other.failures())
                                    .collect(Collectors.joining("\n")));
        };
    }

    default Result<T> mapFailure(UnaryOperator<String> mapper) {
        return switch (this) {
            case Success<T> success -> success;
            case Failure(var cause) -> new Failure<>(mapper.apply(cause));
        };
    }

    // --- [PROJECTIONS]

    default Stream<T> values() {
        return switch (this) {
            case Success(var value) -> Stream.of(value);
            case Failure<T> _ -> Stream.empty();
        };
    }

    default Stream<String> failures() {
        return switch (this) {
            case Success<T> _ -> Stream.empty();
            case Failure(var cause) -> Stream.of(cause);
        };
    }

    // --- [CONSTRUCTORS]

    static String cause(Throwable exception) {
        return Objects.requireNonNullElseGet(exception.getMessage(), exception::toString).strip();
    }

    static <T> Result<List<T>> all(Stream<? extends Result<T>> results) {
        return results.collect(
                Collectors.teeing(
                        Collectors.flatMapping(Result::values, Collectors.toUnmodifiableList()),
                        Collectors.flatMapping(Result::failures, Collectors.joining("\n")),
                        (values, failures) ->
                                failures.isEmpty()
                                        ? new Success<>(values)
                                        : new Failure<>(failures)));
    }
}
