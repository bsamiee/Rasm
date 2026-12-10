package headless;

import module java.base;

import ghidra.program.model.listing.Program;

import org.apache.commons.lang3.StringUtils;

// --- [MODELS] --------------------------------------------------------------------------

public final class Report {

    // --- [RESULTS]

    public sealed interface Result<T> {
        default <R> Result<R> map(Function<? super T, ? extends R> mapper) {
            return switch (this) {
                case Success(var value) -> new Success<>(mapper.apply(value));
                case Failure(var cause) -> new Failure<>(cause);
            };
        }

        default <R> Result<R> flatMap(Function<? super T, Result<R>> mapper) {
            return switch (this) {
                case Success(var value) -> mapper.apply(value);
                case Failure(var cause) -> new Failure<>(cause);
            };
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
    }

    public record Success<T>(T value) implements Result<T> {}

    public record Failure<T>(String cause) implements Result<T> {}

    public static <T> Result<List<T>> all(Stream<Result<T>> results) {
        List<Result<T>> collected = results.toList();
        List<String> failures = collected.stream().flatMap(Result::failures).toList();
        return failures.isEmpty()
                ? new Success<>(collected.stream().flatMap(Result::values).toList())
                : new Failure<>(String.join("\n", failures));
    }

    // --- [SECTIONS]

    public record Section(String name, long count, List<String> lines) {
        public static Section rows(String name, List<String> rows) {
            return new Section(name, rows.size(), rows);
        }

        public static Section comments(String name, List<String> texts) {
            List<String> written = texts.stream().filter(Predicate.not(String::isBlank)).toList();
            return new Section(
                    name,
                    written.size(),
                    written.stream().flatMap(String::lines).map("// "::concat).toList());
        }

        String counter() {
            return name.toLowerCase(Locale.ROOT) + "=" + count;
        }

        Stream<String> text() {
            return Stream.concat(Stream.of(divider(name)), lines.stream());
        }
    }

    private Report() {}

    // --- [LINES]

    public static String divider(String name) {
        return StringUtils.rightPad(subdivider(name) + " ", 90, '-');
    }

    public static String subdivider(String name) {
        return "// --- [" + name + "]";
    }

    public static String write(
            Path out, Program program, List<Section> sections, List<String> arguments)
            throws IOException {
        String counts =
                Stream.concat(
                                sections.stream().map(Section::counter),
                                Stream.of(arguments)
                                        .filter(Predicate.not(List::isEmpty))
                                        .map(each -> "args=" + String.join(" ", each)))
                        .collect(Collectors.joining(" "));
        var index =
                Stream.of(
                        divider("INDEX"),
                        "// %s %s %s"
                                .formatted(program.getName(), program.getLanguageID(), counts));
        Files.createDirectories(out.toAbsolutePath().getParent());
        Files.write(out, Stream.concat(index, sections.stream().flatMap(Section::text)).toList());
        return "Wrote %s %s".formatted(out, counts);
    }
}
