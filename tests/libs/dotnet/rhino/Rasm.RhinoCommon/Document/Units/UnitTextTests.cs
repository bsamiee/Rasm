using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Input;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Document.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnitTextTests {

    // --- [LENGTHS]

    [CulturedFact(["en-US", "de-DE"])]
    public Task LengthTextReadsInTheSpaceUnitByRhinoUnitScale()
        => s_suffixed.Select(s_spaces, Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, space, steps) =>
            Assert.Equal(
                steps * ModelGrid.Model.Absolute * RhinoMath.UnitScale(suffix.System, space.System),
                Quantities.As(await RhinoHost.RunAsync(UnitText.ParseLength(Text(steps, suffix.Text), StringParserSettings.DefaultParseSettings, space.Unit)), space.Unit),
                RhinoMath.SqrtEpsilon * Math.Max(1d, steps * ModelGrid.Model.Absolute * RhinoMath.UnitScale(suffix.System, space.System))));

    [Fact]
    public Task UnitBearingTextInAUnitlessSpaceFailsAsUnreadable()
        => s_suffixed.Select(Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, steps) =>
            Assert.Equal(RhinoReason.Unreadable, (await UnitText.ParseLength(Text(steps, suffix.Text), StringParserSettings.DefaultParseSettings, LengthUnit.None).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason));

    // --- [SCALES]

    [CulturedFact(["en-US", "de-DE"])]
    public Task ScaleTextReducesToItsLowestTerms()
        => Gen.Int[1, 1000].Select(Gen.Int[1, 1000]).SampleAsync(static async (paper, model) => {
            int common = (int)BigInteger.GreatestCommonDivisor(paper, model);
            Assert.Equal(
                (new BigInteger(paper / common), new BigInteger(model / common)),
                (await RhinoHost.RunAsync(UnitText.ParseScale(string.Create(CultureInfo.InvariantCulture, $"{paper}:{model}"), StringParserSettings.DefaultParseSettings, LengthUnit.Millimeters))).Terms);
        });

    [Theory]
    [InlineData("1:0")]
    [InlineData("0:1")]
    [InlineData("1:2:3")]
    [InlineData("1:")]
    [InlineData(":1")]
    [InlineData("1")]
    public async Task MalformedScaleTextFailsAsUnreadable(string text)
        => Assert.Equal(RhinoReason.Unreadable, (await UnitText.ParseScale(text, StringParserSettings.DefaultParseSettings, LengthUnit.Millimeters).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    // --- [GENERATORS]

    private static readonly Gen<(string Text, UnitSystem System)> s_suffixed =
        Gen.OneOf(("mm", UnitSystem.Millimeters), ("cm", UnitSystem.Centimeters), ("m", UnitSystem.Meters), ("in", UnitSystem.Inches), ("ft", UnitSystem.Feet));

    private static readonly Gen<(UnitSystem System, LengthUnit Unit)> s_spaces =
        Gen.OneOf(UnitSystem.Millimeters, UnitSystem.Centimeters, UnitSystem.Meters, UnitSystem.Inches, UnitSystem.Feet).Select(static system => (system, LengthUnit.FromKnownUnitSystem(system)));

    // --- [INPUTS]

    private static string Text(int steps, string suffix) => string.Create(CultureInfo.InvariantCulture, $"{steps * ModelGrid.Model.Absolute}{suffix}");
}
