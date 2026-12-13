package headless;

import module java.base;

import com.google.common.primitives.Ints;

import ghidra.app.decompiler.DecompileOptions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Setting {
    CALLERS("depth", 0, 0),
    CALLEES("depth", 0, 0),
    TIMEOUT("seconds", DecompileOptions.SUGGESTED_DECOMPILE_TIMEOUT_SECS, 1),
    PAYLOAD("megabytes", DecompileOptions.SUGGESTED_MAX_PAYLOAD_BYTES, 1);

    private final String unit;
    private final int fallback;
    private final int minimum;

    Setting(String unit, int fallback, int minimum) {
        this.unit = unit;
        this.fallback = fallback;
        this.minimum = minimum;
    }

    // --- [FORMS]

    private String key() {
        return name().toLowerCase(Locale.ROOT) + "=";
    }

    public String usage() {
        return "[%s<%s>]".formatted(key(), unit);
    }

    public static Optional<Setting> of(String argument) {
        return Arrays.stream(values())
                .filter(setting -> argument.startsWith(setting.key()))
                .findFirst();
    }

    // --- [VALUES]

    public int read(Map<Setting, Integer> settings) {
        return settings.getOrDefault(this, fallback);
    }

    public Result<Map<Setting, Integer>> assign(
            String argument, String script, Set<Setting> accepted) {
        return accepted.contains(this)
                ? Optional.ofNullable(Ints.tryParse(argument.substring(key().length())))
                        .filter(count -> count >= minimum)
                        .<Result<Map<Setting, Integer>>>map(
                                count -> new Result.Success<>(Map.of(this, count)))
                        .orElseGet(() ->
                                new Result.Failure<>(
                                        "Setting `%s` takes integer %s or more"
                                                .formatted(argument, minimum)))
                : new Result.Failure<>(
                        "Script `%s` takes no setting `%s`"
                                .formatted(script, key().replace("=", "")));
    }
}
