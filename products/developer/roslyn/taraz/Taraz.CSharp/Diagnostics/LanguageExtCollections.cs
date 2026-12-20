using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string LanguageExtCollectionsCategory = "LanguageExt.Collections";

    public static readonly DiagnosticDescriptor SeqSpread = Create(
        "TNET1001", LanguageExtCollectionsCategory,
        "Accumulator copied on every step",
        "`{0}` copies `{1}` on every step to add `{2}`, {3}",
        "Building a new collection from the accumulator copies every prior item on each step. Add and Cons grow a Seq in place of a copy, and other collections are assembled once from their parts.",
        [Fixable]);

    public static readonly DiagnosticDescriptor IndexedIter = Create(
        "TNET1002", LanguageExtCollectionsCategory,
        "Indexed `Iter` over a foldable passes index 0, iterate its `Iterable`",
        Replacement,
        "The indexed Foldable operation can supply zero on every call. Iterate through ToIterable to pass each element with its advancing index.",
        [Fixable]);

    public static readonly DiagnosticDescriptor QuadraticTraversal = Create(
        "TNET1003", LanguageExtCollectionsCategory,
        "Chain of binds wraps every earlier step again",
        "`{0}` wraps every earlier step again, {1}",
        "A sequential TraverseM of Seq under IO repeatedly wraps prior steps, and a Trampoline step that returns a pure value after recursion unwinds on the call stack. " +
            "Use one ordered traversal sharing the same execution environment, or return More from Bind.");
}
