package decompiler;

import module java.base;

import ghidra.app.decompiler.DecompileOptions;

// --- [MODELS] --------------------------------------------------------------------------

public record Limits(OptionalInt timeout, OptionalInt payload) {
    public static final Limits STORED = new Limits(OptionalInt.empty(), OptionalInt.empty());

    // --- [OPTIONS]

    void apply(DecompileOptions options) {
        timeout.ifPresent(options::setDefaultTimeout);
        payload.ifPresent(options::setMaxPayloadMBytes);
    }
}
