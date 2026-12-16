extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LiteralToleranceTests : CSharpAnalyzerVerifier<LiteralToleranceRule> {
    [Fact]
    public Task ReportsALiteralToleranceWithADocumentOrDataAccessInReach()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Rhino;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Joins {
            internal static Curve[] Document(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, {|#0:0.01|});

            internal static Curve[] Negated(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, {|#1:-0.01|});

            internal static Curve[] Drawn(DrawEventArgs e, Curve[] segments) => Curve.JoinCurves(segments, {|#2:1|});

            internal static Curve[] Accessed(IDataAccess access, Curve[] segments) => Curve.JoinCurves(segments, {|#3:0.001|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("0.01", "joinTolerance", "doc"),
        Diagnostic().WithLocation(1).WithArguments("-0.01", "joinTolerance", "doc"),
        Diagnostic().WithLocation(2).WithArguments("1", "joinTolerance", "e.RhinoDoc"),
        Diagnostic().WithLocation(3).WithArguments("0.001", "joinTolerance", "access"));

    [Fact]
    public Task KeepsTheDocumentToleranceZeroANamedConstantOrNoDocumentInReach()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;

        internal static class Joins {
            private const double Gap = 0.01;

            internal static Curve[] Read(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, doc.ModelAbsoluteTolerance);

            internal static Curve[] Default(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, 0);

            internal static Curve[] Named(RhinoDoc doc, Curve[] segments) => Curve.JoinCurves(segments, Gap);

            internal static Curve[] Unreached(Curve[] segments) => Curve.JoinCurves(segments, 0.01);
        }
        """);
}
