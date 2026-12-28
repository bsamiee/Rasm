using Taraz.CSharp;
using Taraz.CSharp.Collections;
using Xunit;

namespace Taraz.Tests.CSharp.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FoldedSumTests : CSharpRuleTest<FoldedSumRule> {
    [Fact]
    public Task RewritesBothNestedFoldsInOneFixAllPass()
        => new CSharpCodeFixTest<FoldedSumRule, CSharpCodeFix> {
            NumberOfFixAllIterations = 1,
            TestCode = """
            using System.Collections.Generic;
            using System.Linq;

            internal static class Totals {
                internal static double Read(IEnumerable<IEnumerable<double>> rows) =>
                    rows.{|TNET0605:Aggregate(0d, static (total, row) => total + row.{|TNET0605:Aggregate(0d, static (subtotal, value) => subtotal + value)|})|};
            }
            """,
            FixedCode = """
            using System.Collections.Generic;
            using System.Linq;

            internal static class Totals {
                internal static double Read(IEnumerable<IEnumerable<double>> rows) =>
                    rows.Sum(static row => row.Sum(static value => value));
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task RewritesCheckedIntegerAndDecimalFoldsToBoundSelectors()
        => VerifyCodeFixAsync(
            """
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;

        internal static class Totals {
            internal static int Stream(IEnumerable<string> values) => values.{|TNET0605:Aggregate(0, static (sum, item) => checked(sum + item.Length))|};
            internal static long Reversed(IEnumerable<long> values) => values.{|TNET0605:Aggregate(0L, static (sum, item) => checked(item + sum))|};
            internal static decimal Sequence(Seq<decimal> values) => values.{|TNET0605:Fold(0m, static (sum, item) => sum + item)|};
        }
        """,
            """
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;

        internal static class Totals {
            internal static int Stream(IEnumerable<string> values) => values.Sum(static item => item.Length);
            internal static long Reversed(IEnumerable<long> values) => values.Sum(static item => item);
            internal static decimal Sequence(Seq<decimal> values) => values.Sum(static item => item);
        }
        """);

    [Fact]
    public Task ReplacingAFoldMustPreserveItsSeedPrecisionAndOverflowBehavior()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Generic;
        using System.Linq;
        using System.Linq.Expressions;

        internal static class Totals {
            internal static int Wrapping(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => unchecked(sum + item));
            internal static float SinglePrecision(IEnumerable<float> values) => values.Aggregate(0f, static (sum, item) => sum + item);
            internal static double SignedSeed(IEnumerable<double> values) => values.Aggregate(-0d, static (sum, item) => sum + item);
            internal static decimal ScaledSeed(IEnumerable<decimal> values) => values.Aggregate(0.00m, static (sum, item) => sum + item);
            internal static int ScaledTerm(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => checked(sum + item * 2));
            internal static int Running(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => checked(item * sum + sum));
            internal static decimal Fee(IEnumerable<decimal> values) => values.Aggregate(0.01m, static (sum, item) => sum + item);
            internal static decimal WithProjection(IEnumerable<decimal> values) => values.Aggregate(0m, static (sum, item) => sum + item, static sum => sum * 2);
            internal static Expression<Func<IEnumerable<decimal>, decimal>> Quoted() =>
                values => values.Aggregate(0m, (sum, item) => sum + item);
        }
        """);

    [Fact]
    public Task LeavesFoldsWhenASelectorBindsToAnotherSum()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Generic;
        using System.Linq;

        internal static class Local {
            internal static double Sum<T>(this IEnumerable<T> _, Func<T, double> selector) => selector(default!);
            internal static double Total(IEnumerable<double> values) => values.Aggregate(0d, static (sum, item) => sum + item);
        }
        """);
}
