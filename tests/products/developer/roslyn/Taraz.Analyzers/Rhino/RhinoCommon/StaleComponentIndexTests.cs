extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StaleComponentIndexTests : CSharpAnalyzerVerifier<StaleComponentIndexRule> {
    [Fact]
    public Task ReportsAnIndexReadBeforeAMergeAndUsedAfterIt() => VerifyAnalyzerAsync(
        """
        using Rhino.Geometry;

        internal static class Faces {
            internal static BrepFace Merged(Brep brep, double tolerance) {
                int face = brep.Faces[0].FaceIndex;
                _ = brep.MergeCoplanarFaces(tolerance);
                return brep.Faces[{|#0:face|}];
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("face", "Brep.MergeCoplanarFaces", "brep"));

    [Fact]
    public Task KeepsAnIndexReadAfterTheMerge() => VerifyAnalyzerAsync(
        """
        using Rhino.Geometry;

        internal static class Faces {
            internal static BrepFace Merged(Brep brep, double tolerance) {
                _ = brep.MergeCoplanarFaces(tolerance);
                int face = brep.Faces[0].FaceIndex;
                return brep.Faces[face];
            }
        }
        """);
}
