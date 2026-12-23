using Taraz.CSharp.Projections;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SvdVectorsTests : CSharpRuleTest<IntermediateValueRule> {
    [Fact]
    public Task SingularValuesAloneCanDisableVectorsEvenWhenReadSeveralTimes()
        => VerifyCodeFixAsync(
            """
        using MathNet.Numerics.LinearAlgebra;
        using MathNet.Numerics.LinearAlgebra.Double;
        using MathNet.Numerics.LinearAlgebra.Factorization;

        internal static class Spectra {
            internal static double Norm(DenseMatrix matrix) => matrix.{|TNET0209:Svd(true)|}.L2Norm;

            internal static (int, double) Measure(Matrix<double> matrix) {
                Svd<double> decomposition = matrix.{|TNET0209:Svd(computeVectors: true)|};
                _ = nameof(decomposition.U);
                return (decomposition.Rank, decomposition.ConditionNumber);
            }
        }
        """,
            """
        using MathNet.Numerics.LinearAlgebra;
        using MathNet.Numerics.LinearAlgebra.Double;
        using MathNet.Numerics.LinearAlgebra.Factorization;

        internal static class Spectra {
            internal static double Norm(DenseMatrix matrix) => matrix.Svd(false).L2Norm;

            internal static (int, double) Measure(Matrix<double> matrix) {
                Svd<double> decomposition = matrix.Svd(computeVectors: false);
                _ = nameof(decomposition.U);
                return (decomposition.Rank, decomposition.ConditionNumber);
            }
        }
        """);

    [Fact]
    public Task DisablesVectorsForTheImplicitDefault()
        => VerifyCodeFixAsync(
            """
        using MathNet.Numerics.LinearAlgebra;
        using MathNet.Numerics.LinearAlgebra.Factorization;
        using LanguageExt;

        internal static class Spectra {
            internal static int Upcast(Matrix<double> matrix) => ((Svd<double>)matrix.{|TNET0209:Svd()|}).Rank;

            internal static Fin<double> Condition(Fin<Matrix<double>> source) =>
                from matrix in source
                let spectrum = matrix.{|TNET0209:Svd()|}
                from _ in Prelude.guard<LanguageExt.Common.Error>(spectrum.Rank is 3, LanguageExt.Common.Error.New("Rank"))
                select spectrum.ConditionNumber;

            internal static Finite<int> Record(Finite<Matrix<double>> matrices) =>
                from matrix in matrices
                let decomposition = matrix.{|TNET0209:Svd()|}
                select decomposition.Rank;
        }

        internal sealed class Finite<T> {
            public Finite<R> Select<R>(System.Func<T, R> select) => new();
        }
        """,
            """
        using MathNet.Numerics.LinearAlgebra;
        using MathNet.Numerics.LinearAlgebra.Factorization;
        using LanguageExt;

        internal static class Spectra {
            internal static int Upcast(Matrix<double> matrix) => ((Svd<double>)matrix.Svd(computeVectors: false)).Rank;

            internal static Fin<double> Condition(Fin<Matrix<double>> source) =>
                from matrix in source
                let spectrum = matrix.Svd(computeVectors: false)
                from _ in Prelude.guard<LanguageExt.Common.Error>(spectrum.Rank is 3, LanguageExt.Common.Error.New("Rank"))
                select spectrum.ConditionNumber;

            internal static Finite<int> Record(Finite<Matrix<double>> matrices) =>
                from matrix in matrices
                let decomposition = matrix.Svd(computeVectors: false)
                select decomposition.Rank;
        }

        internal sealed class Finite<T> {
            public Finite<R> Select<R>(System.Func<T, R> select) => new();
        }
        """);

    [Fact]
    public Task KeepsSolvesEscapesQuotedCodeAndOverrides()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;
        using System.Linq.Expressions;
        using MathNet.Numerics.LinearAlgebra;
        using MathNet.Numerics.LinearAlgebra.Double;
        using MathNet.Numerics.LinearAlgebra.Factorization;

        internal static class Spectra {
            internal static Func<Matrix<double>> Deferred(Matrix<double> matrix) {
                Svd<double> decomposition = matrix.Svd(true);
                return () => decomposition.U;
            }

            internal static string Caption(Matrix<double> matrix) {
                Svd<double> decomposition = matrix.Svd(true);
                return nameof(decomposition.Rank);
            }

            internal static int Conditional(Matrix<double> matrix, bool vectors) => matrix.Svd(vectors).Rank;

            internal static Matrix<double> Solve(Matrix<double> matrix, Matrix<double> rhs) {
                Svd<double> decomposition = matrix.Svd();
                return decomposition.Rank > 0 ? decomposition.Solve(rhs) : decomposition.U;
            }

            internal static (Svd<double>, int) Share(Matrix<double> matrix) {
                Svd<double> decomposition = matrix.Svd(true);
                return (decomposition, decomposition.Rank);
            }

            internal static Expression<Func<int>> Quoted(Matrix<double> matrix) => () => matrix.Svd(true).Rank;

            internal static IQueryable<int> Query(IQueryable<Matrix<double>> matrices) =>
                from matrix in matrices
                let decomposition = matrix.Svd(true)
                select decomposition.Rank;

            internal static int Different(Derived matrix) => matrix.Svd().Rank;
        }

        internal sealed class Derived() : DenseMatrix(1) {
            public override Svd<double> Svd(bool computeVectors = true) => base.Svd(computeVectors);
        }
        """);
}
