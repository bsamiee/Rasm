using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DegreesToRadiansTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ConvertingAComputedAngleKeepsItsPrecisionAndEvaluatesItOnce()
        => VerifyCodeFixAsync(
            """
        using System;

        internal static class Angles {
            internal static double Turn(Func<double> read) => {|TNET0606:read() * Math.PI / 180|};

            internal static float Tilt(float degrees) => {|TNET0606:degrees * MathF.PI / 180|};

            internal static Half Convert(Half angle) => {|TNET0606:angle * Half.Pi / (Half)180|};
            internal static Half Gradians(Half angle) => angle * Half.Pi / (Half)200;
        }
        """,
            """
        using System;

        internal static class Angles {
            internal static double Turn(Func<double> read) => double.DegreesToRadians(read());

            internal static float Tilt(float degrees) => float.DegreesToRadians(degrees);

            internal static Half Convert(Half angle) => Half.DegreesToRadians(angle);
            internal static Half Gradians(Half angle) => angle * Half.Pi / (Half)200;
        }
        """);
}
