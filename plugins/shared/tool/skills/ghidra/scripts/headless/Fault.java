package headless;

import module java.base;

import ghidra.program.model.address.Address;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Fault {
    record Refused(String reason) implements Fault {}

    record Invalid(String noun, Object value, String reason) implements Fault {}

    record Thrown(Throwable cause) implements Fault {}

    record Within(String noun, Object value, Fault fault) implements Fault {}

    record AtLine(Path file, long line, Fault fault) implements Fault {}

    record AtAddress(Address address, String subject, Fault fault) implements Fault {}

    // --- [TEXT]

    default String text() {
        return switch (this) {
            case Refused(var reason) -> reason;
            case Invalid(var noun, var value, var reason) -> "%s `%s` %s".formatted(noun, value, reason);
            case Thrown(var cause) ->
                    Objects.requireNonNullElseGet(cause.getMessage(), cause::toString)
                            .lines()
                            .map(String::strip)
                            .filter(Predicate.not(String::isEmpty))
                            .findFirst()
                            .orElseGet(cause::toString);
            case Within(var noun, var value, var fault) ->
                    "%s `%s`: %s".formatted(noun, value, fault.text());
            case AtLine(var file, var line, var fault) ->
                    "%s:%s: %s".formatted(file, line, fault.text());
            case AtAddress(var address, var subject, var fault) ->
                    "%s %s: %s".formatted(address, subject, fault.text());
        };
    }
}
