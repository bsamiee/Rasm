using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MapFlattenTests : CSharpRuleTest<MapFlattenRule> {
    [Fact]
    public Task RewritesAOneArgumentMapThenFlattenToBindAndKeepsIndexedOrForeignMap()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using Local;
        using static LanguageExt.Prelude;

        internal static class Flattened {
            internal static Fin<int> Qualified(Fin<string> text) => {|TNET0808:FinExtensions.Flatten(text.Map(Parse))|};
            internal static Seq<int> Expanded(Seq<int> counts) => {|TNET0808:counts.Map(static count => Seq(count, count)).Flatten()|};
            internal static Option<int> Found(Option<string> key) => {|TNET0808:key.Map(static held => Find(held)).Flatten()|};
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
    public Task BindCannotInferTheResultTypeFromADefaultLiteral()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;

            internal static class Cache {
                internal static Option<int> Miss(Option<string> key) =>
                    key.Map<Option<int>>(static _ => default).Flatten();
            }
            """);
}
