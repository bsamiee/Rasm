package annotation;

import module java.base;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Local {
    String local();

    record Removal(String local, Predicate<String> matcher) implements Local {}

    record Rename(String local, String name, Optional<String> type) implements Local {
        String text() {
            return "%s -> %s".formatted(local, type.map(each -> name + ":" + each).orElse(name));
        }
    }

    // --- [PARSING]

    static Result<Local> of(String at, String entry) {
        int split = entry.lastIndexOf('=');
        return split < 0
                ? new Result.Failure<>("%s local `%s` holds no `=`".formatted(at, entry.strip()))
                : of(at, entry.substring(0, split).strip(), entry.substring(split + 1).strip());
    }

    private static Result<Local> of(String at, String local, String target) {
        try {
            Predicate<String> matcher =
                    local.startsWith("re:")
                            ? Pattern.compile(local.substring("re:".length())).asMatchPredicate()
                            : local::equals;
            var parts = List.of(target.split(":", 2));
            return new Result.Success<>(
                    switch (parts.getFirst().strip()) {
                        case "" -> new Removal(local, matcher);
                        case String name ->
                                new Rename(
                                        local,
                                        name,
                                        parts.stream()
                                                .skip(1)
                                                .map(String::strip)
                                                .filter(Predicate.not(String::isEmpty))
                                                .findFirst());
                    });
        } catch (PatternSyntaxException exception) {
            return new Result.Failure<>(
                    "%s locals regex `%s` did not parse (%s)"
                            .formatted(at, local, exception.getDescription()));
        }
    }
}
