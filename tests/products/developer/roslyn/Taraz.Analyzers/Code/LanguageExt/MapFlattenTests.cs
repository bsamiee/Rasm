using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MapFlattenTests : CSharpCodeFixVerifier<MapFlattenRule> {
    [Fact]
    public Task RewritesAOneArgumentMapThenFlattenToBindAndKeepsIndexedOrForeignMap() => VerifyCodeFixAsync(
        """
        using System;
        using LanguageExt;
        using Local;
        using static LanguageExt.Prelude;

        internal static class Flattened {
            internal static Fin<int> Qualified(Fin<string> text) => {|#0:FinExtensions.Flatten(text.Map(Parse))|};
            internal static Seq<int> Expanded(Seq<int> counts) => {|#1:counts.Map(static count => Seq(count, count)).Flatten()|};
            internal static Option<int> Found(Option<string> key) => {|#2:key.Map(static held => Find(held)).Flatten()|};
            internal static Seq<int> Indexed(Seq<int> counts) => counts.Map(static (count, index) => Seq(count, index)).Flatten();
            internal static Option<int> Boxed(Box<string> box) => box.Map(static held => Find(held)).Flatten();

            private static Fin<int> Parse(string text) => text.Length;
            private static Option<int> Find(string key) => key.Length;
        }

        namespace Local {
            internal sealed record Box<T>(T Value) {
                internal Option<R> Map<R>(Func<T, R> step) => step(Value);
            }
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("FinExtensions.Flatten(text.Map(Parse))"),
            Diagnostic().WithLocation(1).WithArguments("counts.Map(static count => Seq(count, count)).Flatten()"),
            Diagnostic().WithLocation(2).WithArguments("key.Map(static held => Find(held)).Flatten()"),
        ],
        """
        using System;
        using LanguageExt;
        using Local;
        using static LanguageExt.Prelude;

        internal static class Flattened {
            internal static Fin<int> Qualified(Fin<string> text) => text.Bind(Parse);
            internal static Seq<int> Expanded(Seq<int> counts) => counts.Bind(static count => Seq(count, count));
            internal static Option<int> Found(Option<string> key) => key.Bind(static held => Find(held));
            internal static Seq<int> Indexed(Seq<int> counts) => counts.Map(static (count, index) => Seq(count, index)).Flatten();
            internal static Option<int> Boxed(Box<string> box) => box.Map(static held => Find(held)).Flatten();

            private static Fin<int> Parse(string text) => text.Length;
            private static Option<int> Find(string key) => key.Length;
        }

        namespace Local {
            internal sealed record Box<T>(T Value) {
                internal Option<R> Map<R>(Func<T, R> step) => step(Value);
            }
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixAMapThenFlattenHoldingACommentBetweenTheCalls() => VerifyUnfixedAsync(
        """
        using LanguageExt;

        internal static class Flattened {
            internal static Option<int> Found(Option<string> key) => {|#0:key.Map(static held => Find(held)) /* nested */ .Flatten()|};

            private static Option<int> Find(string key) => key.Length;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("key.Map(static held => Find(held)) /* nested */ .Flatten()"));
}
