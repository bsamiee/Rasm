extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class VectorAngleTests : CSharpCodeFixVerifier<RhinoTemplateRule> {
    [Fact]
    public Task ReportsAnArcCosineOfADotProduct() => VerifyCodeFixAsync(
        """
        using System;
        using Rhino.Geometry;

        internal static class Angles {
            internal static double Between(Vector3d first, Vector3d second) => {|TRZ2040:Math.Acos(first * second)|};

            internal static double Opening(Vector3d first, Vector3d second) => {|TRZ2040:Math.Acos(first * second / (first.Length * second.Length))|};
        }
        """,
        """
        using System;
        using Rhino.Geometry;

        internal static class Angles {
            internal static double Between(Vector3d first, Vector3d second) => Vector3d.VectorAngle(first, second);

            internal static double Opening(Vector3d first, Vector3d second) => Vector3d.VectorAngle(first, second);
        }
        """);

    [Fact]
    public Task KeepsAnArcCosineOfAScalar() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Angles {
            internal static double Between(double cosine) => Math.Acos(cosine);
        }
        """);
}
