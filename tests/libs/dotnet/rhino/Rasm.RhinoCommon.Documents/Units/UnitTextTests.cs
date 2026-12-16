using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

public sealed class UnitTextTests {
    [CulturedFact(["en-US", "de-DE"])]
    public Task ASuffixDeterminesPhysicalLengthEvenWhenTheDocumentUsesAnotherUnit()
        => s_suffixed.Select(Gen.OneOf(LengthUnit.Millimeters, LengthUnit.Feet, LengthUnit.Meters), Gen.Int[1, 1_000_000])
            .SampleAsync(static async (suffix, space, steps) => {
                string text = string.Create(CultureInfo.InvariantCulture, $"{steps}{suffix.Text}");
                double expected = steps * suffix.Millimeters;
                UnitsNet.Length parsed = await RhinoHost.RunAsync(UnitText.Length(text, space));
                Assert.Equal(expected, parsed.Millimeters.ToDouble(), RhinoMath.SqrtEpsilon * expected);
            });

    [Fact]
    public Task AUnitlessInputRejectsLengthsWithExplicitUnits()
        => s_suffixed.Select(Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, steps) => {
            string text = string.Create(CultureInfo.InvariantCulture, $"{steps}{suffix.Text}");
            await Expect.FailReasonAsync(UnitText.Number(text), RhinoReason.Unreadable);
            await Expect.FailReasonAsync(UnitText.Length(text, LengthUnit.None), RhinoReason.Unreadable);
        });

    [Theory]
    [InlineData("90°", 0.5)]
    [InlineData("-180°", -1d)]
    public async Task ExplicitDegreesRetainTheirSignAndPhysicalAngle(string text, double turnsOfPi) {
        UnitsNet.Angle angle = await RhinoHost.RunAsync(UnitText.Angle(text));
        Assert.Equal(turnsOfPi * Math.PI, angle.Radians.ToDouble(), RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task AnAngleCannotDiscardTrailingText()
        => await Expect.FailReasonAsync(UnitText.Angle("90° extra"), RhinoReason.Unreadable);

    [CulturedFact(["en-US", "de-DE"])]
    public Task MixedUnitScalesPreservePhysicalProportionsInLowestTerms()
        => Gen.Int[1, 1000].Select(Gen.Int[1, 1000], Gen.Int[2, 50], Gen.OneOf(":", "=")).SampleAsync(static async (paper, model, factor, separator) => {
            string text = string.Create(CultureInfo.InvariantCulture, $"{paper * factor} mm {separator} {model * factor} m");
            (BigInteger numerator, BigInteger denominator) = (await RhinoHost.RunAsync(UnitText.Scale(text, LengthUnit.Millimeters))).Terms;
            Assert.Equal(denominator * paper, numerator * model * 1000);
            Assert.Equal(BigInteger.One, BigInteger.GreatestCommonDivisor(numerator, denominator));
            Assert.True(numerator.Sign > 0);
        });

    [Theory]
    [InlineData("1:0")]
    [InlineData("0:1")]
    [InlineData("1:2:3")]
    [InlineData("1 mm = 2 m trailing")]
    [InlineData("-1:2")]
    [InlineData("1:")]
    [InlineData(":1")]
    [InlineData("1")]
    public async Task MalformedScaleTextFailsAsUnreadable(string text)
        => await Expect.FailReasonAsync(UnitText.Scale(text, LengthUnit.Millimeters), RhinoReason.Unreadable);

    private static readonly Gen<(string Text, double Millimeters)> s_suffixed =
        Gen.OneOf(("mm", 1d), ("cm", 10d), ("m", 1000d), ("in", 25.4d), ("ft", 304.8d));
}
