extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MeshAppendTests : CSharpCodeFixVerifier<RhinoTemplateRule> {
    [Fact]
    public Task ReportsAnAppendPerMeshInALoop() => VerifyCodeFixAsync(
        """
        using System.Collections.Generic;
        using Rhino.Geometry;

        internal static class Joins {
            internal static void Join(Mesh joined, List<Mesh> parts) {
                {|TRZ2030:foreach (Mesh part in parts) joined.Append(part);|}
            }
        }
        """,
        """
        using System.Collections.Generic;
        using Rhino.Geometry;

        internal static class Joins {
            internal static void Join(Mesh joined, List<Mesh> parts) {
                joined.Append(parts);
            }
        }
        """);

    [Fact]
    public Task KeepsALoopThatTransformsEachPart() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using Rhino.Geometry;

        internal static class Joins {
            internal static void Join(Mesh joined, List<Mesh> parts, Transform placement) {
                foreach (Mesh part in parts) {
                    part.Transform(placement);
                    joined.Append(part);
                }
            }
        }
        """);
}
