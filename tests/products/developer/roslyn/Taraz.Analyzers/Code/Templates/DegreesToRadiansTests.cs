using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DegreesToRadiansTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task ReportsAWrittenFactorFromDegrees() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Angles {
            internal static double Turn(double degrees) => {|TRZ3124:degrees * Math.PI / 180|};

            internal static float Tilt(float degrees) => {|TRZ3124:degrees * MathF.PI / 180|};
        }
        """,
        """
        using System;

        internal static class Angles {
            internal static double Turn(double degrees) => double.DegreesToRadians(degrees);

            internal static float Tilt(float degrees) => float.DegreesToRadians(degrees);
        }
        """);

    [Fact]
    public Task KeepsAFactorOfAnotherConstant() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Angles {
            internal static double Grade(double degrees) => degrees * Math.PI / 200;
        }
        """);
}
