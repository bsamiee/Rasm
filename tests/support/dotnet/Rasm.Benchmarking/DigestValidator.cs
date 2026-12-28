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

    public static ulong HashSequence(ReadOnlySequence<byte> bytes) {
        XxHash64 digest = new();
        foreach (ReadOnlyMemory<byte> segment in bytes)
            digest.Append(segment.Span);

        return digest.GetCurrentHashAsUInt64();
    }

    // --- [INVARIANTS]

    public static T Required<T>(T? value, [CallerArgumentExpression(nameof(value))] string name = "") where T : class
        => value ?? throw new InvalidOperationException($"Benchmark fixture {name} has not been initialized.");

    public static void Require(string label, bool condition) => _ = condition ? unit : throw new InvalidDataException($"Benchmark invariant violated for '{label}'.");

    public static void RequireEqual<T>(string label, T expected, T actual)
        => _ = EqualityComparer<T>.Default.Equals(expected, actual) ? unit : throw new InvalidDataException($"Benchmark mismatch for '{label}': expected {expected}, observed {actual}.");

    public static void RequireFiniteInRange(string label, double value, double minInclusive, double maxInclusive)
        => _ = value >= minInclusive && value <= maxInclusive
            ? unit
            : throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Benchmark range violation for '{label}': {value} outside [{minInclusive}, {maxInclusive}]."));
}
