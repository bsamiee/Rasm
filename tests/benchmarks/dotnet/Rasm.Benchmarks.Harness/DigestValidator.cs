using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;

namespace Rasm.Benchmarks.Harness;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DigestValidator {

    // --- [HASHING]

    public static ulong HashBytes(ReadOnlySpan<byte> bytes) => XxHash64.HashToUInt64(bytes);

    public static ulong HashFloats(ReadOnlySpan<float> values) => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static ulong HashDoubles(ReadOnlySpan<double> values) => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static ulong HashVectors(ReadOnlySpan<Vector4> values) => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static ulong HashIntegers(ReadOnlySpan<int> values) => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static UInt128 Hash128(ReadOnlySpan<byte> bytes) => XxHash128.HashToUInt128(bytes);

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

    public static void RequireVectorClose(string label, Vector4 expected, Vector4 actual, float tolerance) {
        Vector4 delta = Vector4.Abs(expected - actual);
        float maxDelta = float.Max(float.Max(delta.X, delta.Y), float.Max(delta.Z, delta.W));
        if (!float.IsFinite(maxDelta) || maxDelta > tolerance)
            throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Anti-mirage vector mismatch for '{label}': max channel delta {maxDelta} > {tolerance}."));
    }
}
