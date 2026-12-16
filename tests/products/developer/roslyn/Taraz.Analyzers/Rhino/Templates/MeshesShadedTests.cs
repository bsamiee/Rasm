extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MeshesShadedTests : CSharpCodeFixVerifier<RhinoTemplateRule> {
    [Fact]
    public Task ReportsAShadedDrawPerMeshWithOneMaterial() => VerifyCodeFixAsync(
        """
        using System.Collections.Generic;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Previews {
            internal static void Draw(DisplayPipeline pipeline, List<Mesh> meshes, GrasshopperDisplayMaterial material) {
                {|TRZ2041:foreach (Mesh mesh in meshes) pipeline.DrawMeshShaded(mesh, material);|}
            }
        }
        """,
        """
        using System.Collections.Generic;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Previews {
            internal static void Draw(DisplayPipeline pipeline, List<Mesh> meshes, GrasshopperDisplayMaterial material) {
                pipeline.DrawMeshesShaded(meshes, material);
            }
        }
        """);

    [Fact]
    public Task KeepsADisplayMaterialPerMesh() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Previews {
            internal static void Draw(DisplayPipeline pipeline, List<Mesh> meshes, DisplayMaterial material) {
                foreach (Mesh mesh in meshes) pipeline.DrawMeshShaded(mesh, material);
            }
        }
        """);
}
