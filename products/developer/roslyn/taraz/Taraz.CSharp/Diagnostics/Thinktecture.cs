using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string ThinktectureCategory = "Thinktecture";

    public static readonly DiagnosticDescriptor ThrowingFactory = Create(
        "TNET1101", ThinktectureCategory,
        "Throwing factory on runtime data, return `Fin` through `Validate`",
        "`{0}` throws on {1}, {2}",
        "A validating factory and its key conversion throw for a rejected value, computed arguments included. " +
            "A reference assembly omits the validation body, so its generated factories count as validating.");

    public static readonly DiagnosticDescriptor OneSidedBound = Create(
        "TNET1102", ThinktectureCategory,
        "Validation bounds allow an infinite value",
        "`{0}` can pass `ValidateFactoryArguments` with an infinite value, require `{1}.IsFinite({0})` or bounds that reject both infinities",
        "A floating-point validation path can accept infinity even after a lower or upper bound. Evaluate both infinities through comparisons, Boolean patterns and guarded arms.");

    public static readonly DiagnosticDescriptor EnumScan = Create(
        "TNET1103", ThinktectureCategory,
        "Smart enum items scanned for a key, call the generated lookup",
        "`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key",
        "An Items search can use the generated lookup when the probe is stable and the comparison agrees with the configured key comparer.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SpanKeyLookup = Create(
        "TNET1104", ThinktectureCategory,
        "Smart enum key copied to a string, pass the span",
        "`{0}` receives the span copied into a string, pass the span to its `ReadOnlySpan<char>` overload",
        "A generated character-span overload avoids the string allocation when the comparer, result and remaining parameters agree. Keep the original argument order.",
        [Fixable]);
}
