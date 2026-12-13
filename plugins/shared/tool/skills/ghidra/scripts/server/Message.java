package server;

import module java.base;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Message {
    record Stop() implements Message {}

    record Run(String program, String script, List<String> arguments) implements Message {}

    // --- [PARSING]

    static Result<Message> parse(String line) {
        List<String> cells =
                Arrays.stream(line.strip().split("\t"))
                        .filter(Predicate.not(String::isEmpty))
                        .toList();
        return cells.size() > 1
                ? new Result.Success<>(
                        new Run(cells.getFirst(), cells.get(1), cells.subList(2, cells.size())))
                : List.of("stop").equals(cells)
                        ? new Result.Success<>(new Stop())
                        : new Result.Failure<>(
                                "Request `%s` matches no form <program> <script> <argument>... | stop"
                                        .formatted(line));
    }
}
