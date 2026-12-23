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
}
