using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class DegreesToRadiansTests : CodeFixVerifier<TemplateRule, CSharpCodeFix, CSharpCodeFixTest<TemplateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ConvertingAComputedAngleKeepsItsPrecisionAndEvaluatesItOnce()
        => VerifyCodeFixAsync(
            """
        using System;

        internal static class Angles {
            internal static double Turn(Func<double> read) => {|TRZ3124:read() * Math.PI / 180|};

            internal static float Tilt(float degrees) => {|TRZ3124:degrees * MathF.PI / 180|};

            internal static Half Convert(Half angle) => {|TRZ3124:angle * Half.Pi / (Half)180|};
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
