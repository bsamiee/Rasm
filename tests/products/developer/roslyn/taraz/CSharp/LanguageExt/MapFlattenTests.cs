using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MapFlattenTests : CSharpRuleTest<MapFlattenRule> {
    [Fact]
    public Task RewritesAOneArgumentMapThenFlattenToBindAndKeepsIndexedOrForeignMap()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;
            using LanguageExt;
            using Local;
            using static LanguageExt.Prelude;

            internal static class Flattened {
                internal static Fin<int> Qualified(Fin<string> text) => {{edit("{|TNET0808:FinExtensions.Flatten(text.Map(Parse))|}", "text.Bind(Parse)")}};
                internal static Seq<int> Expanded(Seq<int> counts) => {{edit(
                    "{|TNET0808:counts.Map(static count => Seq(count, count)).Flatten()|}", "counts.Bind(static count => Seq(count, count))")}};
                internal static Option<int> Found(Option<string> key) => {{edit("{|TNET0808:key.Map(static held => Find(held)).Flatten()|}", "key.Bind(static held => Find(held))")}};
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
        });

    [Fact]
    public Task FixAllRetainsBothNestedEditsInEvaluationOrderInOnePass()
        => VerifyAsync(new() {
            NumberOfIncrementalIterations = 2,
            NumberOfFixAllIterations = 1,
            Rewrite = static edit => $$"""
            using LanguageExt;

            public static class Pricing {
                public static Option<int> Total(Option<string> input)
                    => {{edit("{|TNET0808:{|TNET0808:input.Map(Parse).Flatten()|}.Map(Discount).Flatten()|}", "input.Bind(Parse).Bind(Discount)")}};

                private static Option<int> Parse(string value) => value.Length;
                private static Option<int> Discount(int amount) => amount / 2;
            }
            """,
        });

    [Fact]
    public Task FixAllLeavesTheConditionalSelectorAndItsDiagnosticIntact()
        => VerifyAsync(new() {
            FixedState = { MarkupHandling = MarkupMode.Allow },
            NumberOfIncrementalIterations = 1,
            NumberOfFixAllIterations = 1,
            Rewrite = static edit => $$"""
            using LanguageExt;

            public static class Pricing {
                public static Option<int> Total(Option<string> input)
                    => {|TNET0808:{{edit("{|TNET0808:input.Map(Parse).Flatten()|}", "input.Bind(Parse)")}}
            #if WHOLESALE
                        .Map(BulkDiscount)
            #else
                        .Map(RetailDiscount)
            #endif
                        .Flatten()|};

                private static Option<int> Parse(string value) => int.TryParse(value, out int price) ? price : default(Option<int>);
                private static Option<int> BulkDiscount(int price) => price / 2;
                private static Option<int> RetailDiscount(int price) => price * 9 / 10;
            }
            """,
        });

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
