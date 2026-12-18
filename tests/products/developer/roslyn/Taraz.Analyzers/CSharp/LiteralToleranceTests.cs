using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class LiteralToleranceTests : CodeFixVerifier<LiteralToleranceRule, RhinoCodeFix, CSharpCodeFixTest<LiteralToleranceRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AResidualToleranceCanBeZeroButCannotBeNegative()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;

        internal static class Systems {
            private const double Gap = 1.0 / 1024;

            internal static double[]? Solve(Matrix matrix, double[] rhs)
                => matrix.BackSolve(b: rhs, zeroTolerance: {|TRZ2037:-Gap|});

            internal static Point3d[]? Solve(Matrix matrix, Point3d[] rhs)
                => matrix.BackSolvePoints({|TRZ2037:double.NaN|}, rhs);

            internal static double[]? Exact(Matrix matrix, double[] rhs) => matrix.BackSolve(-0.0, rhs);

            internal static Point3d[]? Approximate(Matrix matrix, Point3d[] rhs) => matrix.BackSolvePoints(Gap, rhs);

            internal static Curve[] Join(RhinoDoc doc, Curve[] parts, bool fine)
                => Curve.JoinCurves(parts, fine ? 0.01 : doc.ModelAbsoluteTolerance);
        }
        """);
}
