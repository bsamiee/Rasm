using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SeqSpreadTests : CSharpCodeFixVerifier<SeqSpreadRule> {
    [Fact]
    public Task RewritesASpreadCopyingTheStepAccumulatorToAddOrCons() => VerifyCodeFixAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Folded(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|#0:[.. held, value * 2]|});
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|#1:[value, .. held]|});
            internal static Seq<int> Paired(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|#3:[.. held, value, value * 2]|});
            internal static Seq<int> Looped(int[] values) {
                Seq<int> held = [];
                foreach (int value in values)
                    held = {|#2:[.. held, value]|};
                return held;
            }
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("[.. held, value * 2]", "held", "value * 2"),
            Diagnostic().WithLocation(1).WithArguments("[value, .. held]", "held", "value"),
            Diagnostic().WithLocation(2).WithArguments("[.. held, value]", "held", "value"),
            Diagnostic().WithLocation(3).WithArguments("[.. held, value, value * 2]", "held", "value"),
        ],
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Folded(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => held.Add(value * 2));
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => value.Cons(held));
            internal static Seq<int> Paired(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => held.Add(value).Add(value * 2));
            internal static Seq<int> Looped(int[] values) {
                Seq<int> held = [];
                foreach (int value in values)
                    held = held.Add(value);
                return held;
            }
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixASpreadHoldingACommentOrSeveralPrependedItems() => VerifyUnfixedAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Accumulated {
            internal static Seq<int> Commented(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|#0:[.. /* source */ held, value]|});
            internal static Seq<int> Prepended(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => {|#1:[value, value * 2, .. held]|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("[.. /* source */ held, value]", "held", "value"),
        Diagnostic().WithLocation(1).WithArguments("[value, value * 2, .. held]", "held", "value"));

    [Fact]
    public Task KeepsSpreadsOfArraysSeedsAndOtherSequences() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Spread {
            internal static int[] Arrayed(int[] values) {
                int[] copied = [];
                foreach (int value in values)
                    copied = [.. copied, value];
                return copied;
            }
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
