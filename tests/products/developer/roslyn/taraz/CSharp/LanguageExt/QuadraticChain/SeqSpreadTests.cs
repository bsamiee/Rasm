using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.QuadraticChain;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SeqSpreadTests : CSharpRuleTest<SeqSpreadRule> {
    [Fact]
    public Task AppendingPreservesSourceOrderAndPrependingPlacesTheItemFirst()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Folded(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|TNET1001:[.. held, value * 2]|});
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|TNET1001:[value, .. held]|});
            internal static Seq<int> Paired(Seq<int> values, System.Func<int> read) => values.Fold(Seq<int>(), (held, value) => {|TNET1001:[.. held, read(), value, read()]|});
            internal static Seq<int> Looped(int[] values) {
                Seq<int> held = [];
                foreach (int value in values)
                    held = {|TNET1001:[.. held, value]|};
                return held;
            }
        }
        """,
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Folded(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => held.Add(value * 2));
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => value.Cons(held));
            internal static Seq<int> Paired(Seq<int> values, System.Func<int> read) => values.Fold(Seq<int>(), (held, value) => held.Add(read()).Add(value).Add(read()));
            internal static Seq<int> Looped(int[] values) {
                Seq<int> held = [];
                foreach (int value in values)
                    held = held.Add(value);
                return held;
            }
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixASpreadHoldingACommentSeveralPrependedItemsOrAnArray()
        => VerifyUnfixedAsync(
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Commented(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|TNET1001:[.. /* source */ held, value]|});
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|TNET1001:[value, value * 2, .. held]|});
            internal static int[] Arrayed(int[] values) {
                int[] copied = [];
                foreach (int value in values)
                    copied = {|TNET1001:[.. copied, value]|};
                return copied;
            }
        }
        """);

    [Fact]
    public Task KeepsSpreadsOfSeedsAndOtherSequences()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Spread {
            internal static Seq<int> Captured(Seq<int> values) =>
                values.Fold(Seq<int>(), static (held, item) => Capture([.. held, item]));

            private static Seq<int> Capture(Seq<int> values, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(values))] string text = "") =>
                values.Add(text.Length);

            internal static Seq<int> Seeded(Seq<int> values, Seq<int> seed) => values.Fold(Seq<int>(), (held, value) => [.. seed, value]);
            internal static Seq<int> Copied(int[] values, Seq<int> seed) {
                Seq<int> held = seed;
                Seq<int> last = [];
                foreach (int value in values)
                    last = [.. held, value];
                return last;
            }
            internal static Seq<int> Joined(Seq<int> head, int tail) => [.. head, tail];
        }
        """);
}
