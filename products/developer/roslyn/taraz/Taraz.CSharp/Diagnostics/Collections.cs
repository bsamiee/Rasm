using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string CollectionsCategory = "Collections";

    public static readonly DiagnosticDescriptor DefaultComparison = Create(
        "TNET0501", CollectionsCategory,
        "Type parameter `default` read as absence, state absence in the producer's result",
        "`{0}` reads `default` of a type parameter as absence, {1}",
        "A comparer or equality test against default(T) can confuse a valid value with absence, as default(int) is 0. A type parameter known to be a reference type has null alone.");

    public static readonly DiagnosticDescriptor AllocatedTypeCast = Create(
        "TNET0502", CollectionsCategory,
        "Cast to a type the call never creates",
        "`{0}` always creates a `{1}`, so the result is never a `{2}`, create the `{2}` with its constructor or from its native handle",
        "The requested native class does not select the managed type. A cast to a derived type throws, and a type test is always false.");

    public static readonly DiagnosticDescriptor Fill = Create(
        "TNET0503", CollectionsCategory,
        "Loop storing one value in each element, call `Fill`",
        Replacement,
        "A loop that writes the same value to every element can use Fill whether it visits the elements in ascending or descending order.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ValueEquality = Create(
        "TNET0504", CollectionsCategory,
        "Compared value holds a collection that compares by reference, hold one that compares its elements",
        "`{0}` holds `{1}`, which compares by reference, so equal contents compare unequal, hold a collection comparing its elements or declare `Equals`",
        "A record or tuple compares each member through its default comparer, and arrays and framework collections compare by identity. " +
            "Types the compilation never compares are left alone.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UnorderedComparison = Create(
        "TNET0505", CollectionsCategory,
        "NaN passes a relational refusal, test the accepted range",
        "`{0}` lets a NaN `{2}` from `{1}` through, test the range `{2}` must lie in",
        "Every relational test of NaN is false, so a test naming refused values accepts NaN. Parsed and decoded floating-point values can be NaN. " +
            "State the accepted range or check `IsFinite` first.");

    public static readonly DiagnosticDescriptor DroppedComparer = Create(
        "TNET0506", CollectionsCategory,
        "Collection rebuilt from its entries without its comparer, pass the comparer again",
        "`{0}` rebuilds `{1}` with the default comparer, so keys equal under `{2}` no longer match, pass `{2}` again",
        "A dictionary or set constructor, conversion or collection expression reads entries alone and compares keys by default unless the call names a comparer. " +
            "Sources that name no comparer in view are left alone.");

    public static readonly DiagnosticDescriptor EmptySequence = Create(
        "TNET0507", CollectionsCategory,
        "Null test on a member that throws for an empty sequence, read an element that can be null",
        "`{0}` throws on an empty input before the null test reads its result, {1}",
        "First, Last and Single throw on an empty sequence, and Min, Max, MinBy and MaxBy throw when their result is a non-nullable value type. A null test cannot observe an empty input.",
        [Fixable]);
}
