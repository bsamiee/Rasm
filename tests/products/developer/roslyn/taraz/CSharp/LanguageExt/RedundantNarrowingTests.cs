using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RedundantNarrowingTests : CSharpRuleTest<RedundantNarrowingRule> {
    [Fact]
    public Task OnlyAnIdentityNarrowingOnTheConcreteCarrierCanDisappear()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using LanguageExt;
            using LanguageExt.Traits;
            using static LanguageExt.Prelude;

            internal static class Sample {
                internal static Fin<int> NarrowedAs(Fin<int> value) => {{edit("value.{|TNET0804:As()|}", "value")}};
                internal static Option<int> NarrowedPlus(Option<int> value) => {{edit("{|TNET0804:+value|}", "value")}};
                internal static Seq<int> NarrowedLower(Seq<int> value) => {{edit("{|TNET0804:value >> lower|}", "value")}};
                internal static string Caption(Option<int> value) => Describe(+value);
                private static string Describe(Option<int> value, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(value))] string text = "") => text;

                internal static Option<int> TraitedAs(K<Option, int> value) => value.As();
                internal static Option<int> TraitedPlus(K<Option, int> value) => +value;
                internal static Option<int> TraitedLower(K<Option, int> value) => value >> lower;
                internal static Fin<int> Widened(Fin<int>.Succ value) => value.As();
            }

            namespace Custom {
                internal static class CustomNarrowing {
                    internal static Fin<int> Preserve(Fin<int> value) => value.As();

                    internal static Fin<int> As(this K<Fin, int> value) => ((Fin<int>)value).Map(static held => held + 99);
                }
            }
            """,
        });
}
