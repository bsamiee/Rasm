using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CheckReason(string Message) : IFaultReason;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TelemetryFixtures {
    internal static CheckReason Reason { get; } = new("outside the accepted range");

    internal static ulong Digest(string label, string text) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(text.AsSpan()));
}
