using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RadiansToDegreesTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task ReportsAWrittenFactorFromRadians() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Angles {
            internal static double Turn(double radians) => {|TRZ3125:radians * 180 / Math.PI|};

            internal static float Tilt(float radians) => {|TRZ3125:radians * 180 / MathF.PI|};
        }
        """,
        """
        using System;

        internal static class Angles {
            internal static double Turn(double radians) => double.RadiansToDegrees(radians);

            internal static float Tilt(float radians) => float.RadiansToDegrees(radians);
        }
        """);

    [Fact]
    public Task KeepsAFactorOfAnotherConstant() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Angles {
            internal static double Grade(double radians) => radians * 200 / Math.PI;
        }
        """);
}
