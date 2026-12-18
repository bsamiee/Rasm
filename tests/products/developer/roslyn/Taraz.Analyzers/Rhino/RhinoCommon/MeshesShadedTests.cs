using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class MeshesShadedTests : CodeFixVerifier<MeshesShadedRule, RhinoCodeFix, CSharpCodeFixTest<MeshesShadedRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RepeatedDrawsCanShareABatchWhenMeshAndMaterialStayTheSame()
        => VerifyCodeFixAsync("""
        using System.Linq;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Preview {
            internal static void Draw(DisplayPipeline display, Mesh part, GrasshopperDisplayMaterial material) {
                {|TRZ2041:foreach (Mesh mesh in Enumerable.Repeat(part, 3)) display.DrawMeshShaded(mesh, material);|}
                {|TRZ2041:foreach (Mesh mesh in new[] { part, part }) display.DrawMeshShaded(mesh, material);|}
            }
        }
        """,
        """
        using System.Linq;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Preview {
            internal static void Draw(DisplayPipeline display, Mesh part, GrasshopperDisplayMaterial material) {
                display.DrawMeshesShaded(Enumerable.Repeat(part, 3), material);
                display.DrawMeshesShaded(new[] { part, part }, material);
            }
        }
        """);

    [Fact]
    public Task BatchingCannotReorderDistinctMeshesOrEvaluateAMaterialOnlyOnce()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Linq;
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Preview {
            internal static void Draw(DisplayPipeline display, Mesh a, Mesh b, GrasshopperDisplayMaterial material, Func<GrasshopperDisplayMaterial> next) {
                foreach (Mesh mesh in new[] { a, a, b }) display.DrawMeshShaded(mesh, material);
                foreach (Mesh mesh in Enumerable.Repeat(a, 3)) display.DrawMeshShaded(mesh, next());
            }
        }
        """);
}
