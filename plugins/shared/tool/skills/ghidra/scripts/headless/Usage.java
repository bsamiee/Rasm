package headless;

import module java.base;

// --- [MODELS] --------------------------------------------------------------------------

public record Usage(String script, String form) {

    // --- [REFUSALS]

    public IllegalArgumentException refusal(String cause) {
        return new IllegalArgumentException("%s\nusage: %s %s".formatted(cause, script, form));
    }

    public void reject(Stream<String> causes) {
        Optional.of(causes.collect(Collectors.joining("\n")))
                .filter(Predicate.not(String::isEmpty))
                .ifPresent(cause -> {
                    throw refusal(cause);
                });
    }

    public <T> List<T> values(Stream<Result<T>> results) {
        return switch (Result.all(results)) {
            case Result.Success(var values) -> values;
            case Result.Failure(var cause) -> throw refusal(cause);
        };
    }

    public <T> Stream<Result<T>> require(boolean present, String noun) {
        return present
                ? Stream.empty()
                : Stream.of(new Result.Failure<>("Arguments name no " + noun));
    }

    // --- [OPERANDS]

    public Path out(String... args) {
        return Arrays.stream(args)
                .findFirst()
                .map(Path::of)
                .orElseThrow(() -> refusal("Arguments name no " + form.split(" ", 2)[0]));
    }

    public List<String> operands(String... args) {
        return Arrays.asList(args).subList(Math.min(1, args.length), args.length);
    }

    public Path only(String... args) {
        reject(operands(args).stream().map("Argument `%s` follows the output path"::formatted));
        return out(args);
    }

    public void none(String... args) {
        reject(Arrays.stream(args).map("Argument `%s` matches no usage form"::formatted));
    }
}
