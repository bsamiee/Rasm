using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StaleComponentIndexTests : CodeFixVerifier<InvalidatedValueRule, RhinoCodeFix, CSharpCodeFixTest<InvalidatedValueRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task CompactionInvalidatesOnlyEarlierIndicesFromTheEditedBrep()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Edges {
            internal static BrepEdge Compact(Brep shape, double tolerance) {
                var edges = shape.Edges;
                BrepEdge edge = edges[2];
                int saved = edge.EdgeIndex;
                Brep alias = shape;
                alias.JoinEdges(compact: true, edgeIndex1: 1, edgeIndex0: 0, joinTolerance: tolerance);
                return edges[{|#0:saved|}];
            }

            internal static BrepEdge Deferred(Brep shape, Brep other) {
                int saved = shape.Edges[2].EdgeIndex;
                shape.JoinEdges(compact: false, edgeIndex1: 1, edgeIndex0: 0, joinTolerance: 0.01);
                other.Compact();
                return shape.Edges[saved];
            }

            internal static BrepFace Reread(Brep shape, double tolerance) {
                int face = shape.Faces[0].FaceIndex;
                shape.MergeCoplanarFaces(tolerance);
                face = shape.Faces[0].FaceIndex;
                return shape.Faces[face];
            }
        }
        """,
        Diagnostic("TRH0208").WithLocation(0).WithArguments("saved", "Brep.JoinEdges", "shape"));

    [Fact]
    public Task AFailedMergeKeepsTheOldFaceAndLoggingTheOldIndexIsAlwaysSafe()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Faces {
            internal static BrepFace Merge(Brep shape, double tolerance, System.Action<int> log) {
                int prior = shape.Faces[0].FaceIndex;
                int saved = prior;
                if (!shape.MergeCoplanarFaces(tolerance)) return shape.Faces[saved];
                log(saved);
                return shape.Faces[{|TRH0208:saved|}];
            }
        }
        """);

    [Fact]
    public Task DeletingANamedViewCanShiftLaterPositions()
        => VerifyAnalyzerAsync("""
        using Rhino.DocObjects;
        using Rhino.DocObjects.Tables;

        internal static class Views {
            internal static ViewInfo? Removed(NamedViewTable views, string name) {
                int saved = views.FindByName(name);
                NamedViewTable alias = views;
                if (saved < 1 || !alias.Delete(0)) return null;
                return views[{|TRH0208:saved|}];
            }

            internal static ViewInfo? Retained(NamedViewTable views, NamedViewTable other, string name) {
                int saved = views.FindByName(name);
                if (saved < 0) return null;
                _ = other.Delete(0);
                if (!views.Delete(0)) return views[saved];
                return null;
            }
        }
        """);
}
