using System.Collections.Generic;
using System.Globalization;
using Rasm.Benchmarking;

namespace Rasm.Drafting.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DraftingFixtures {

    // --- [NAMES]

    internal static Seq<string> Disciplines { get; } = ["A", "S", "M", "E", "P", "C", "L", "F", "G", "I", "Q", "T"];

    internal static StandardName Name(NamingStandard standard, params string[] values)
        => StandardName.Validated(standard, toHashMap(standard.Fields.Zip(values))).ThrowIfFail();

    internal static string Number(int value, int digits = 1)
        => value.ToString(string.Create(CultureInfo.InvariantCulture, $"D{digits}"), CultureInfo.InvariantCulture);

    // --- [DIGESTS]

    internal static ulong Digest(string label, IEnumerable<string> texts)
        => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(string.Join('\n', texts).AsSpan()));
}
