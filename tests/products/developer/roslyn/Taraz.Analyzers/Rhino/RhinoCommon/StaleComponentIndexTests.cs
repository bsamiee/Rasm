extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class StaleComponentIndexTests : CSharpAnalyzerVerifier<StaleComponentIndexRule> {
    [Fact]
    public Task CompactionInvalidatesOnlyEarlierIndicesFromTheEditedBrep()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Edges {
            internal static BrepEdge Compact(Brep shape, double tolerance) {
                int saved = shape.Edges[2].EdgeIndex;
                Brep alias = shape;
                alias.JoinEdges(compact: true, edgeIndex1: 1, edgeIndex0: 0, joinTolerance: tolerance);
                return shape.Edges[{|#0:saved|}];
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
        Diagnostic().WithLocation(0).WithArguments("saved", "Brep.JoinEdges", "shape"));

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
                return shape.Faces[{|TRZ2049:saved|}];
            }
        }
        """);
}
