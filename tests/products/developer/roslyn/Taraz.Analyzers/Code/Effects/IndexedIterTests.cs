using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IndexedIterTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task RewritesIndexedIterOverAFoldableToIterable() => VerifyCodeFixAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Logged {
            internal static Unit Each<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> => {|TRZ1026:items.Iter((index, item) => log(item, index))|};
            internal static Unit Counted<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> => items.ToIterable().Iter(log);
        }
        """,
        """
        using System;
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Logged {
            internal static Unit Each<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> => items.ToIterable().Iter(log);
            internal static Unit Counted<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> => items.ToIterable().Iter(log);
        }
        """);
}
