using System.Buffers;
using System.Collections.Generic;
using System.Globalization;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.Benchmarking;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DigestValidator {

    // --- [HASHING]

    public static ulong HashSpan<T>(ReadOnlySpan<T> values) where T : unmanaged => XxHash64.HashToUInt64(MemoryMarshal.AsBytes(values));

    public static ulong HashSequence(ReadOnlySequence<byte> bytes) => bytes.IsSingleSegment ? XxHash64.HashToUInt64(bytes.FirstSpan) : Segmented(bytes);

    private static ulong Segmented(ReadOnlySequence<byte> bytes) {
        XxHash64 digest = new();
        foreach (ReadOnlyMemory<byte> segment in bytes)
            digest.Append(segment.Span);

        return digest.GetCurrentHashAsUInt64();
    }

    // --- [INVARIANTS]

    public static T Required<T>(T? value, [CallerArgumentExpression(nameof(value))] string name = "") where T : class
        => value ?? throw new InvalidOperationException($"Benchmark fixture {name} has not been initialized.");

    public static ulong RequireNonZeroDigest(string label, ulong digest) => digest is not 0UL ? digest : throw new InvalidDataException($"Benchmark failed for '{label}': digest evaluated to zero.");

    public static void RequireEqual(string label, ulong expected, ulong actual)
        => _ = expected == actual ? unit : throw new InvalidDataException($"Benchmark mismatch for '{label}': expected 0x{expected:X16}, observed 0x{actual:X16}.");

    public static void RequireEqual<T>(string label, T expected, T actual)
        => _ = EqualityComparer<T>.Default.Equals(expected, actual) ? unit : throw new InvalidDataException($"Benchmark mismatch for '{label}': expected {expected}, observed {actual}.");

    public static void Require(string label, bool condition) => _ = condition ? unit : throw new InvalidDataException($"Benchmark invariant violated for '{label}'.");

    public static void RequireFiniteInRange(string label, double value, double minInclusive, double maxInclusive)
        => _ = double.IsFinite(value) && value >= minInclusive && value <= maxInclusive
            ? unit
            : throw new InvalidDataException(
                string.Create(CultureInfo.InvariantCulture, $"Benchmark range violation for '{label}': {value} outside [{minInclusive}, {maxInclusive}]."));
}
