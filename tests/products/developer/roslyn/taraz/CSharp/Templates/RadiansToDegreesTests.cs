using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RadiansToDegreesTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ConversionKeepsThePrecisionOfTheAngleAndItsDivisor()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;

            internal static class Angles {
                internal static double Turn(double radians) => {{edit("{|TNET0607:radians * 180 / Math.PI|}", "double.RadiansToDegrees(radians)")}};

                internal static float Tilt(float start, float end) => {{edit("{|TNET0607:(end - start) * 180 / MathF.PI|}", "float.RadiansToDegrees(end - start)")}};

                internal static Half Convert(Half angle) => {{edit("{|TNET0607:angle * (Half)180 / Half.Pi|}", "Half.RadiansToDegrees(angle)")}};
                internal static Half Gradians(Half angle) => angle * (Half)200 / Half.Pi;
            }
            """,
        });
}
