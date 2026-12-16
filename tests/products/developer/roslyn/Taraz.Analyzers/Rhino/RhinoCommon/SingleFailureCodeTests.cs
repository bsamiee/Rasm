extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SingleFailureCodeTests : CSharpCodeFixVerifier<SingleFailureCodeRule> {
    [Fact]
    public Task ReplacesOneFailureCodeWithTheSignOfTheResult()
        => VerifyCodeFixAsync("""
        using Rhino.Geometry;

        internal static class MeshEdits {
            internal static bool Collapsed(Mesh mesh, double limit, bool wider) {
                int count = wider ? mesh.CollapseFacesByEdgeLength(true, limit) : mesh.CollapseFacesByEdgeLength(false, limit);
                return {|#0:count != -1|};
            }

            internal static bool ReportsOnlyOne(Mesh mesh, double limit)
                => {|#1:mesh.CollapseFacesByEdgeLength(false, limit) is not -2|};

            internal static bool Failed(Mesh mesh, double limit)
                => {|#2:mesh.CollapseFacesByEdgeLength(true, limit) == -2|};
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("CollapseFacesByEdgeLength", "-1"),
            Diagnostic().WithLocation(1).WithArguments("CollapseFacesByEdgeLength", "-2"),
            Diagnostic().WithLocation(2).WithArguments("CollapseFacesByEdgeLength", "-2"),
        ],
        """
        using Rhino.Geometry;

        internal static class MeshEdits {
            internal static bool Collapsed(Mesh mesh, double limit, bool wider) {
                int count = wider ? mesh.CollapseFacesByEdgeLength(true, limit) : mesh.CollapseFacesByEdgeLength(false, limit);
                return count >= 0;
            }

            internal static bool ReportsOnlyOne(Mesh mesh, double limit)
                => mesh.CollapseFacesByEdgeLength(false, limit) >= 0;

            internal static bool Failed(Mesh mesh, double limit)
                => mesh.CollapseFacesByEdgeLength(true, limit) < 0;
        }
        """);

    [Fact]
    public Task KeepsASignTestBothCodesAndValuesFromElsewhere()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class MeshEdits {
            internal static bool Replaced(Mesh mesh, double edge, int external) {
                int count = mesh.CollapseFacesByEdgeLength(false, edge);
                count = external;
                return count != -1;
            }

            internal static bool SeveralSources(Mesh mesh, double edge, int external, bool bypass) {
                int count = bypass ? external : mesh.CollapseFacesByEdgeLength(false, edge);
                return count != -1;
            }

            internal static bool CountsAnyFailure(Mesh mesh, double edge)
                => mesh.CollapseFacesByEdgeLength(false, edge) >= 0;

            internal static bool CountsBothKnownFailures(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(false, edge);
                return count == -1 || count == -2;
            }
        }
        """);
}
