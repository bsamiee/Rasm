package headless;

// --- [MODELS] --------------------------------------------------------------------------

public record Outcome<E extends Enum<E>>(E status, String row) {}
