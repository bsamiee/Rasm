package headless;

import module java.base;

import ghidra.program.model.address.Address;

import org.apache.commons.lang3.StringUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed interface Fault {

    // --- [VARIANTS]

    record Refused(String reason) implements Fault {}

    record Invalid(String noun, Object value, String reason) implements Fault {}

    record Exceeded(String noun, long bound, String unit) implements Fault {}

    record Mismatch(String wanted, String present) implements Fault {}

    record Thrown(Throwable cause) implements Fault {}

    record Within(String noun, Object value, Fault fault) implements Fault {}

    record AtLine(Path file, long line, Fault fault) implements Fault {}

    record AtAddress(Address address, String subject, Fault fault) implements Fault {}

    // --- [RENDERING]

    default String text() {
        return switch (this) {
            case Refused(var reason) -> reason;
            case Invalid(var noun, var value, var reason) ->
                    "%s `%s` %s".formatted(noun, value, reason);
            case Exceeded(var noun, long bound, var unit) ->
                    "%s exceeds %s %s".formatted(noun, bound, unit);
            case Mismatch(var wanted, var present) ->
                    "wants `%s`, keeps `%s`".formatted(wanted, present);
            case Thrown(var cause) ->
                    StringUtils.stripToEmpty(cause.getMessage())
                            .lines()
                            .findFirst()
                            .orElseGet(cause::toString);
            case Within(var noun, var value, var fault) ->
                    "%s `%s`: %s".formatted(noun, value, fault.text());
            case AtLine(var file, long line, var fault) ->
                    "%s:%s: %s".formatted(file, line, fault.text());
            case AtAddress(var address, var subject, var fault) ->
                    "%s %s: %s".formatted(address, subject, fault.text());
        };
    }
}
