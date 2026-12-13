package headers;

import module java.base;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Argument {
    String FORM = "<report> <header>... [-I<dir>]... [-D<name>[=<value>]]... [-imacros <file>]...";

    Pattern DEFINE = Pattern.compile("-D[A-Za-z_]\\w*(=.*)?");

    record Header(Path file) implements Argument {}

    record Include(Path directory) implements Argument {}

    record Define(String option) implements Argument {}

    record Macros(String defines) implements Argument {}

    // --- [PARSING]

    static Stream<Result<Argument>> parse(List<String> tokens) {
        return tokens.stream()
                .gather(
                        Gatherer.<String, Deque<String>, Result<Argument>>ofSequential(
                                ArrayDeque::new,
                                Gatherer.Integrator.ofGreedy((pending, token, sink) ->
                                        switch (pending.poll()) {
                                            case null ->
                                                    "-imacros".equals(token)
                                                            ? pending.add(token)
                                                            : sink.push(of(token));
                                            case String _ -> sink.push(macros(token));
                                        }),
                                (pending, sink) ->
                                        pending.stream().map(Argument::of).forEach(sink::push)));
    }

    private static Result<Argument> of(String token) {
        return switch (token) {
            case String _ when token.startsWith("-I") ->
                    existing(Path.of(token.substring(2)), Files::isDirectory)
                            .<Result<Argument>>map(path -> new Result.Success<>(new Include(path)))
                            .orElseGet(() ->
                                    new Result.Failure<>(
                                            "Include `%s` names no directory".formatted(token)));
            case String _ when DEFINE.matcher(token).matches() ->
                    new Result.Success<>(new Define(token));
            case String _ when !token.startsWith("-") ->
                    existing(Path.of(token), Files::isRegularFile)
                            .<Result<Argument>>map(path -> new Result.Success<>(new Header(path)))
                            .orElseGet(() ->
                                    new Result.Failure<>(
                                            "Header `%s` names no file".formatted(token)));
            case String _ ->
                    new Result.Failure<>("Argument `%s` matches no usage form".formatted(token));
        };
    }

    private static Optional<Path> existing(Path path, Predicate<Path> test) {
        return Optional.of(path.toAbsolutePath().normalize()).filter(test);
    }

    private static Result<Argument> macros(String file) {
        try {
            return new Result.Success<>(new Macros(Files.readString(Path.of(file))));
        } catch (IOException exception) {
            return new Result.Failure<>(
                    "Macros file `%s` is unreadable, %s".formatted(file, Result.cause(exception)));
        }
    }
}
