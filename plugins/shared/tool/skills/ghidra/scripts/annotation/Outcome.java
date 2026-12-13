package annotation;

import module java.base;

import ghidra.program.model.address.Address;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Outcome(Outcome.Status status, String row) {
    public enum Status {
        NAMED,
        LABELED,
        TYPED,
        REMOVED,
        RENAMED,
        REJECTED
    }

    public static Outcome of(Status status, Address address, Result<String> result) {
        return switch (result) {
            case Result.Success(var text) -> new Outcome(status, address + " " + text);
            case Result.Failure(var cause) ->
                    new Outcome(
                            Status.REJECTED,
                            "%s %s: %s"
                                    .formatted(
                                            address,
                                            status.name().toLowerCase(Locale.ROOT),
                                            cause));
        };
    }
}
