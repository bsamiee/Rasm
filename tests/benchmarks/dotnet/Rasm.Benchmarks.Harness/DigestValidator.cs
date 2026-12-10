using System.Globalization;
using System.IO.Hashing;
using System.Runtime.InteropServices;

namespace Rasm.Benchmarks.Harness;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DigestValidator {

    // --- [HASHING]

    public static ulong HashSpan<T>(ReadOnlySpan<T> values) where T : unmanaged =>
        XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    // --- [ASSERTIONS]

    public static ulong RequireNonZeroDigest(string label, ulong digest) =>
        digest is not 0UL ? digest : throw new InvalidDataException($"Anti-mirage oracle failed for '{label}': digest evaluated to zero.");

    public static void RequireEqual(string label, ulong expected, ulong actual) {
        if (expected != actual)
            throw new InvalidDataException($"Anti-mirage oracle mismatch for '{label}': expected 0x{expected:X16}, observed 0x{actual:X16}.");
    }

    public static void RequireEqual<T>(string label, T expected, T actual) where T : IEquatable<T> {
        if (!expected.Equals(actual))
            throw new InvalidDataException($"Anti-mirage oracle mismatch for '{label}': expected {expected}, observed {actual}.");
    }

    public static void Require(string label, bool condition) {
        if (!condition)
            throw new InvalidDataException($"Anti-mirage invariant violated for '{label}'.");
    }

    public static void RequireFiniteInRange(string label, double value, double minInclusive, double maxInclusive) {
        if (!double.IsFinite(value) || value < minInclusive || value > maxInclusive)
            throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Anti-mirage range violation for '{label}': {value} outside [{minInclusive}, {maxInclusive}]."));
    }
}
