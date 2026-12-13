package headless;

import module java.base;

import com.google.common.primitives.Ints;

import org.apache.commons.lang3.StringUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Setting {
    CALLERS("depth", 0),
    CALLEES("depth", 0),
    TIMEOUT("seconds", 1),
    PAYLOAD("megabytes", 1);

    private final String key = name().toLowerCase(Locale.ROOT);
    private final String unit;
    private final int minimum;

    Setting(String unit, int minimum) {
        this.unit = unit;
        this.minimum = minimum;
    }

    public record Assignment(Setting setting, int value) {}

    // --- [FORMS]

    public String usage() {
        return "[%s=<%s>]".formatted(key, unit);
    }

    public static Optional<Setting> of(String argument) {
        return Arrays.stream(values())
                .filter(setting -> argument.startsWith(setting.key + "="))
                .findFirst();
    }

    // --- [VALUES]

    public Result<Assignment> assign(String argument, String script, Set<Setting> accepted) {
        return accepted.contains(this)
                ? Result.of(
                                Optional.ofNullable(
                                                Ints.tryParse(StringUtils.substringAfter(argument, "=")))
                                        .filter(count -> count >= minimum),
                                () -> new Fault.Invalid(
                                        "Setting", argument, "takes integer %s or more".formatted(minimum)))
                        .map(count -> new Assignment(this, count))
                : new Result.Failure<>(
                        new Fault.Invalid("Script", script, "takes no setting `%s`".formatted(key)));
    }
}
