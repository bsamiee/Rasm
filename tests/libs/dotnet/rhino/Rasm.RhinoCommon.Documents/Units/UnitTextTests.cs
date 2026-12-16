using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

public sealed class UnitTextTests {
    [CulturedFact(["en-US", "de-DE"])]
    public Task LengthTextReadsInTheSpaceUnitByRhinoUnitScale()
        => s_suffixed.Select(s_spaces, Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, space, steps) =>
            Assert.Equal(
                steps * ModelGrid.Model.Absolute * RhinoMath.UnitScale(suffix.System, space.System),
                Quantities.As(await RhinoHost.RunAsync(UnitText.Length(string.Create(CultureInfo.InvariantCulture, $"{steps * ModelGrid.Model.Absolute}{suffix.Text}"), space.Unit)), space.Unit),
                RhinoMath.SqrtEpsilon * Math.Max(1d, steps * ModelGrid.Model.Absolute * RhinoMath.UnitScale(suffix.System, space.System))));

    [Fact]
    public Task UnitBearingTextInAUnitlessSpaceFailsAsUnreadable()
        => s_suffixed.Select(Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, steps) =>
            Assert.Equal(RhinoReason.Unreadable, (await UnitText.Length(string.Create(CultureInfo.InvariantCulture, $"{steps * ModelGrid.Model.Absolute}{suffix.Text}"), LengthUnit.None).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason));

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
        => Assert.Equal(RhinoReason.Unreadable, (await UnitText.Scale(text, LengthUnit.Millimeters).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    private static readonly Gen<(string Text, UnitSystem System)> s_suffixed =
        Gen.OneOf(("mm", UnitSystem.Millimeters), ("cm", UnitSystem.Centimeters), ("m", UnitSystem.Meters), ("in", UnitSystem.Inches), ("ft", UnitSystem.Feet));

    private static readonly Gen<(UnitSystem System, LengthUnit Unit)> s_spaces =
        Gen.OneOf(UnitSystem.Millimeters, UnitSystem.Centimeters, UnitSystem.Meters, UnitSystem.Inches, UnitSystem.Feet).Select(static system => (system, LengthUnit.FromKnownUnitSystem(system)));
}
