using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class IndexedIterTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task MovingTheIndexToTheLastArgumentPreservesTheItemType()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Logged {
            internal static Unit Each<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> => {|TNET1002:items.Iter((index, item) => log(item, index))|};
            internal static Unit Qualified<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> =>
                {|TNET1002:Foldable.iter((n, text) => log(text, n), items)|};
            internal static Unit PreludeCall<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> =>
                {|TNET1002:Prelude.iter((position, entry) => log(entry, position), items)|};
            internal static Unit Counted(Iterable<string> items, Action<string, int> log) => items.Iter(log);
        }
        """,
            """
        using System;
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Logged {
            internal static Unit Each<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> => items.ToIterable().Iter(log);
            internal static Unit Qualified<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> =>
                items.ToIterable().Iter(log);
            internal static Unit PreludeCall<F>(K<F, string> items, Action<string, int> log) where F : Foldable<F> =>
                items.ToIterable().Iter(log);
            internal static Unit Counted(Iterable<string> items, Action<string, int> log) => items.Iter(log);
        }
        """);
}
