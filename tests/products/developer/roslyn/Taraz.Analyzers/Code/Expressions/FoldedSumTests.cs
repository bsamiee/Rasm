using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FoldedSumTests : CSharpCodeFixVerifier<FoldedSumAnalyzer, ExpressionsCodeFix> {

    [Fact]
    public Task RewritesCheckedIntegerAndDecimalFoldsToBoundSelectors() => VerifyCodeFixAsync(
        """
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;

        internal static class Totals {
            internal static int Stream(IEnumerable<string> values) => values.{|TRZ3122:Aggregate(0, static (sum, item) => checked(sum + item.Length))|};
            internal static decimal Sequence(Seq<decimal> values) => values.{|TRZ3122:Fold(0m, static (sum, item) => sum + item)|};
        }
        """,
        """
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;

        internal static class Totals {
            internal static int Stream(IEnumerable<string> values) => values.Sum(static item => item.Length);
            internal static decimal Sequence(Seq<decimal> values) => values.Sum(static item => item);
        }
        """);

    [Fact]
    public Task PreservesOverflowPrecisionSeedAndResultProjection() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using System.Linq;

        internal static class Totals {
            internal static int Wrapping(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => unchecked(sum + item));
            internal static float SinglePrecision(IEnumerable<float> values) => values.Aggregate(0f, static (sum, item) => sum + item);
            internal static double SignedSeed(IEnumerable<double> values) => values.Aggregate(-0d, static (sum, item) => sum + item);
            internal static decimal ScaledSeed(IEnumerable<decimal> values) => values.Aggregate(0.00m, static (sum, item) => sum + item);
            internal static int ScaledTerm(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => checked(sum + item * 2));
            internal static decimal WithProjection(IEnumerable<decimal> values) => values.Aggregate(0m, static (sum, item) => sum + item, static sum => sum * 2);
        }
        """);

    [Fact]
    public Task LeavesFoldsWhenASelectorBindsToAnotherSum() => VerifyAnalyzerAsync(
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
