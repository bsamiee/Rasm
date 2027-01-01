using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DegreesToRadiansTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ConvertingAComputedAngleKeepsItsPrecisionAndEvaluatesItOnce()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;

            internal static class Angles {
                internal static double Turn(Func<double> read) => {{edit("{|TNET0606:read() * Math.PI / 180|}", "double.DegreesToRadians(read())")}};

                internal static float Tilt(float degrees) => {{edit("{|TNET0606:degrees * MathF.PI / 180|}", "float.DegreesToRadians(degrees)")}};

                internal static Half Convert(Half angle) => {{edit("{|TNET0606:angle * Half.Pi / (Half)180|}", "Half.DegreesToRadians(angle)")}};
                internal static Half Gradians(Half angle) => angle * Half.Pi / (Half)200;
            }
            """,
        });
}
