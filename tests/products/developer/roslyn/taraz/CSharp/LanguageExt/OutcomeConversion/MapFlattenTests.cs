using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class MapFlattenTests : CodeFixVerifier<MapFlattenRule, CSharpCodeFix, CSharpCodeFixTest<MapFlattenRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RewritesAOneArgumentMapThenFlattenToBindAndKeepsIndexedOrForeignMap()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using Local;
        using static LanguageExt.Prelude;

        internal static class Flattened {
            internal static Fin<int> Qualified(Fin<string> text) => {|TRZ1012:FinExtensions.Flatten(text.Map(Parse))|};
            internal static Seq<int> Expanded(Seq<int> counts) => {|TRZ1012:counts.Map(static count => Seq(count, count)).Flatten()|};
            internal static Option<int> Found(Option<string> key) => {|TRZ1012:key.Map(static held => Find(held)).Flatten()|};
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
    public Task ReportsWithoutAFixAMapThenFlattenHoldingACommentBetweenTheCalls()
        => new CSharpCodeFixTest<MapFlattenRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;

        internal static class Flattened {
            internal static Option<int> Found(Option<string> key) => {|TRZ1012:key.Map(static held => Find(held)) /* nested */ .Flatten()|};

            private static Option<int> Find(string key) => key.Length;
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task BindCannotInferTheResultTypeFromADefaultLiteral()
        => new CSharpCodeFixTest<MapFlattenRule, CSharpCodeFix> {
            TestCode = """
            using LanguageExt;

            internal static class Cache {
                internal static Option<int> Miss(Option<string> key) =>
                    key.Map<Option<int>>(static _ => default).Flatten();
            }
            """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);
}
