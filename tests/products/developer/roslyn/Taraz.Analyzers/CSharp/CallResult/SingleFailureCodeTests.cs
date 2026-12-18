using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.CallResult;

public sealed class SingleFailureCodeTests : CodeFixVerifier<SingleFailureCodeRule, RhinoCodeFix, CSharpCodeFixTest<SingleFailureCodeRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyOneFailureCodeCanDescribeTheSameCollapse()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Faces {
            internal static bool Failed(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(false, edge);
                return {|TRZ2019:-2 == count && count is -1|};
            }

            internal static bool Succeeded(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(false, edge);
                return {|TRZ2019:count is not -1 || -2 != count|};
            }

            internal static bool Recoverable(Mesh mesh, double edge)
                => mesh.CollapseFacesByEdgeLength(false, edge) == -2;

            internal static bool BothFailed(Mesh first, Mesh second, double edge) {
                int left = first.CollapseFacesByEdgeLength(false, edge);
                int right = second.CollapseFacesByEdgeLength(false, edge);
                return left == -1 && right == -2;
            }

            internal static bool FailedEitherWay(Mesh mesh, double edge) {
                int count = mesh.CollapseFacesByEdgeLength(false, edge);
                return count == -1 || count == -2;
            }
        }
        """);
}
