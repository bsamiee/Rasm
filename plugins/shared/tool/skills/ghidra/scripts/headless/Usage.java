package headless;

import module java.base;

// --- [MODELS] --------------------------------------------------------------------------

public record Usage(String script, Optional<String> out, String operands) {
    public record Operands(Path out, List<String> rest) {}

    public Usage(String script, String out, String operands) {
        this(script, Optional.of(out), operands);
    }

    public Usage(String script, String operands) {
        this(script, Optional.empty(), operands);
    }

    // --- [REFUSALS]

    public IllegalArgumentException refusal(List<Fault> faults) {
        String form =
                Stream.concat(out.map("<%s>"::formatted).stream(), Stream.of(operands))
                        .filter(Predicate.not(String::isEmpty))
                        .collect(Collectors.joining(" "));
        return new IllegalArgumentException(
                Stream.concat(
                                faults.stream().map(Fault::text),
                                Stream.of("usage: %s %s".formatted(script, form)))
                        .collect(Collectors.joining("\n")));
    }

    public <T> T value(Result<T> result) {
        return switch (result) {
            case Result.Success(var value) -> value;
            case Result.Failure(var faults) -> throw refusal(faults);
        };
    }

    public <T> List<T> values(Stream<Result<T>> results) {
        return value(Result.all(results));
    }

    public static <T> Result<List<T>> nonEmpty(List<T> values, String noun) {
        return Result.cond(
                !values.isEmpty(),
                () -> values,
                () -> new Fault.Refused("Arguments name no " + noun));
    }

    // --- [OPERANDS]

    public Operands split(String... args) {
        return value(
                Result.cond(
                        args.length > 0,
                        () -> new Operands(
                                Path.of(args[0]), List.of(args).subList(1, args.length)),
                        () -> new Fault.Refused("Arguments name no <%s>".formatted(out.orElseThrow()))));
    }

    public Path only(String... args) {
        Operands operands = split(args);
        none(operands.rest().toArray(String[]::new));
        return operands.out();
    }

    public void none(String... args) {
        if (args.length > 0) {
            throw refusal(
                    Arrays.stream(args)
                            .<Fault>map(argument ->
                                    new Fault.Invalid("Argument", argument, "matches no usage form"))
                            .toList());
        }
    }
}
