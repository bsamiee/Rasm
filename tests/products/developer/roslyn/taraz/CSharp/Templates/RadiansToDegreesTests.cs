using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RadiansToDegreesTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ConversionKeepsThePrecisionOfTheAngleAndItsDivisor()
        => VerifyCodeFixAsync(
            """
        using System;

        internal static class Angles {
            internal static double Turn(double radians) => {|TNET0607:radians * 180 / Math.PI|};

            internal static float Tilt(float start, float end) => {|TNET0607:(end - start) * 180 / MathF.PI|};

            internal static Half Convert(Half angle) => {|TNET0607:angle * (Half)180 / Half.Pi|};
            internal static Half Gradians(Half angle) => angle * (Half)200 / Half.Pi;
        }
        """,
            """
        using System;

        internal static class Angles {
            internal static double Turn(double radians) => double.RadiansToDegrees(radians);

            internal static float Tilt(float start, float end) => float.RadiansToDegrees(end - start);

            internal static Half Convert(Half angle) => Half.RadiansToDegrees(angle);
            internal static Half Gradians(Half angle) => angle * (Half)200 / Half.Pi;
        }
        """);
}
