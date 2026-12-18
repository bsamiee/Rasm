using System.Numerics.Tensors;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class TensorPredicateTests : CodeFixVerifier<TensorPredicateRule, CSharpCodeFix, CSharpCodeFixTest<TensorPredicateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AllMustStillAcceptAnEmptySpanAfterTheCopyIsRemoved()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;
        using static LanguageExt.Prelude;

        internal static class Samples {
            internal static bool Finite(ReadOnlySpan<double> readings)
                => readings.ToArray().{|#1:All(double.IsFinite)|};

            internal static bool NaN(float[] readings)
                => Enumerable.{|TRZ3032:Any(predicate: static x => float.IsNaN(x), source: readings.AsSpan().ToArray())|};

            internal static bool Narrowed(double k1, double k2, double p1, double p2, double k3)
                => Seq(k1, k2, p1, p2, k3).ForAll(static coefficient => float.IsFinite((float)coefficient));

            internal static bool HasOdd(int a, int b)
                => Seq(a, b).{|TRZ3032:Exists(int.IsOddInteger)|};

            internal static bool Held(double[] data) => data.{|#2:All(double.IsFinite)|};

            internal static bool Inline(double before, double after)
                => ((double[])[before, after]).{|#0:All(double.IsFinite)|};

            internal static bool Divisor(float value)
                => new[] { value, -0f }.{|TRZ3032:Any(float.IsNegative)|};
        }
        """,
            Diagnostic("TRZ3032").WithLocation(0).WithArguments(nameof(TensorPrimitives.IsFiniteAll), ""),
            Diagnostic("TRZ3032").WithLocation(1).WithArguments(nameof(TensorPrimitives.IsFiniteAll), " and accept an empty span"),
            Diagnostic("TRZ3032").WithLocation(2).WithArguments(nameof(TensorPrimitives.IsFiniteAll), " and accept an empty span"));

    [Fact]
    public Task PreservesNullThrowingPredicatesDeferredSourcesAndQuotedCode()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;
        using System.Linq.Expressions;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Samples {
            internal static bool NullThrows(double[]? data) => data!.All(double.IsFinite);
            internal static bool DefinedByCaller(Seq<double> data) => data.ForAll(double.IsFinite);
            internal static bool Deferred(System.Collections.Generic.IEnumerable<double> data)
                => Seq(data).ForAll(double.IsFinite);
            internal static bool CatchesOverflow(double a, double b)
                => Seq(a, b).ForAll(x => int.IsEvenInteger(checked((int)x)));
            internal static bool Mutates(ReadOnlySpan<double> data, Func<bool> validate)
                => data.ToArray().All(x => validate() && double.IsFinite(x));
            internal static bool EvaluatesArgument(ReadOnlySpan<double> data)
                => data.ToArray().All(x => double.IsFinite(1 / x));
            internal static bool NeedsOneRead(Func<double[]> data)
                => data().AsSpan().ToArray().All(double.IsFinite);
            internal static bool DistinctApi(ReadOnlySpan<double> data)
                => Other.All(data.ToArray(), double.IsFinite);
            internal static Expression<Func<bool>> Quoted(double a, double b)
                => () => new[] { a, b }.All(double.IsFinite);
            internal static bool Empty() => ((double[])[]).All(double.IsFinite);
        }

        internal static class Other {
            internal static bool All(double[] data, Func<double, bool> predicate) => false;
        }
        """);
}
