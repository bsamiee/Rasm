package server;

import module java.base;

import headless.Fault;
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
        return switch (cells) {
            case List<String> run when run.size() > 1 ->
                    new Result.Success<>(
                            new Run(run.getFirst(), run.get(1), run.subList(2, run.size())));
            case List<String> stop when stop.equals(List.of("stop")) ->
                    new Result.Success<>(new Stop());
            case List<String> _ ->
                    new Result.Failure<>(
                            new Fault.Invalid(
                                    "Request",
                                    line,
                                    "matches no form <program> <script> <argument>... | stop"));
        };
    }
}
