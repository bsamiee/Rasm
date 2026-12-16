using System.Buffers;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Microsoft.IO;

namespace Rasm.Benchmarking;

public static class DigestValidator {
    public static ulong HashSpan<T>(ReadOnlySpan<T> values) where T : unmanaged => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static ulong HashPixels(string label, ReadOnlySpan<Vector4> pixels) {
        Require(label, !pixels.IsEmpty && pixels.ContainsAnyExcept(pixels[0]));
        Require(label, !MemoryMarshal.Cast<Vector4, float>(pixels).ContainsAnyExceptInRange(float.MinValue, float.MaxValue));
        return RequireNonZeroDigest(label, HashSpan(pixels));
    }

    extension(RecyclableMemoryStream stream) {
        public ulong Digest(string label) {
            ReadOnlySequence<byte> bytes = stream.GetReadOnlySequence();
            return RequireNonZeroDigest(label, bytes.IsSingleSegment
                ? XxHash64.HashToUInt64(bytes.FirstSpan)
                : Segmented(bytes));
        }
    }

    private static ulong Segmented(ReadOnlySequence<byte> bytes) {
        XxHash64 digest = new();
        foreach (ReadOnlyMemory<byte> segment in bytes)
            digest.Append(segment.Span);
        return digest.GetCurrentHashAsUInt64();
    }

    public static ulong RequireNonZeroDigest(string label, ulong digest)
        => digest is not 0UL ? digest : throw new InvalidDataException($"Benchmark failed for '{label}': digest evaluated to zero.");

    public static void RequireEqual(string label, ulong expected, ulong actual)
        => _ = expected == actual ? unit : throw new InvalidDataException($"Benchmark mismatch for '{label}': expected 0x{expected:X16}, observed 0x{actual:X16}.");

    public static void RequireEqual<T>(string label, T expected, T actual) where T : IEquatable<T>
        => _ = expected.Equals(actual) ? unit : throw new InvalidDataException($"Benchmark mismatch for '{label}': expected {expected}, observed {actual}.");

    public static void Require(string label, bool condition) => _ = condition ? unit : throw new InvalidDataException($"Benchmark invariant violated for '{label}'.");

    public static void RequireFiniteInRange(string label, double value, double minInclusive, double maxInclusive)
        => _ = double.IsFinite(value) && value >= minInclusive && value <= maxInclusive
            ? unit
            : throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Benchmark range violation for '{label}': {value} outside [{minInclusive}, {maxInclusive}]."));
}
