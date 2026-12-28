using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnitTextTests {
    private static readonly LengthUnit s_custom = LengthUnit.FromCustomUnitSystem("brick module", 0.25d);

    // --- [LENGTHS]

    [CulturedFact(["en-US", "de-DE"])]
    public Task ASuffixDeterminesPhysicalLengthEvenWhenTheDocumentUsesAnotherUnit()
        => Gen.OneOf((Text: "mm", Millimeters: 1d), (Text: "cm", Millimeters: 10d), (Text: "m", Millimeters: 1000d), (Text: "in", Millimeters: 25.4d), (Text: "ft", Millimeters: 304.8d))
            .Select(Gen.OneOf(LengthUnit.Millimeters, LengthUnit.Feet, LengthUnit.Meters, s_custom), Gen.Int[1, 1_000_000])
            .SampleAsync(static async (suffix, space, steps) => {
                UnitsNet.Length parsed = await RhinoHost.RunAsync(UnitText.ParseLength(string.Create(CultureInfo.InvariantCulture, $"{steps}{suffix.Text}"), space));
                Assert.Equal(steps * suffix.Millimeters, parsed.Millimeters.ToDouble(), RhinoMath.SqrtEpsilon * steps * suffix.Millimeters);
            });

    [Fact]
    public async Task ACustomUnitIsReadByItsOwnSymbol()
        => Assert.Equal(UnitsNet.Length.FromMillimeters(750), await RhinoHost.RunAsync(UnitText.ParseLength($"3 {s_custom.DisplaySymbol}", s_custom)));

    [Theory]
    [InlineData("5'-3 1/2\"", 63.5d)]
    [InlineData("-5'-3 1/2\"", -63.5d)]
    [InlineData("5'-0 1/2\"", 60.5d)]
    [InlineData("12'-0\"", 144d)]
    [InlineData("7'-11 15/16\"", 95.9375d)]
    [InlineData("3 1/2\"", 3.5d)]
    [InlineData("1/16\"", 0.0625d)]
    public async Task ALengthTypedInFeetAndInchesComesBackAsTheSameText(string text, double inches) {
        DocumentUnits units = DocumentUnits.Validated(LengthUnit.Feet, ModelGrid.Model, DistanceDisplayMode.FeetInches, 4).ThrowIfFail();
        UnitsNet.Length length = await RhinoHost.RunAsync(UnitText.ParseLength(text, units.Length));

        Assert.Equal(UnitsNet.Length.FromInches(Quantities.Exact(inches)), length);
        Assert.Equal((text, text), (units.Format(length), units.Format(Quantities.As(length, units.Length))));
    }

    [Fact]
    public async Task AUnitlessDocumentTakesNeitherAStatedLengthNorANumberBesideOne() {
        await Expect.FailReasonAsync(UnitText.ParseLength("3mm", LengthUnit.None), RhinoReason.Unreadable);
        await Expect.FailReasonAsync(UnitText.ParseScale("1 mm : 50", LengthUnit.None), RhinoReason.Unreadable);
    }

    [Fact]
    public async Task AnAngleAddsItsDegreesAndMinutesAndCannotDiscardTrailingText() {
        Assert.Equal(2.5d, (await RhinoHost.RunAsync(UnitText.ParseAngle("2deg30'"))).Degrees.ToDouble(), RhinoMath.SqrtEpsilon);
        await Expect.FailReasonAsync(UnitText.ParseAngle("2deg30' extra"), RhinoReason.Unreadable);
    }

    // --- [SCALES]

    [Theory]
    [InlineData("1/4\" = 1'-0\"", 1, 48)]
    [InlineData("1 1/2\"=1'-0\"", 1, 8)]
    [InlineData("1\" = 5'-4\"", 1, 64)]
    [InlineData("6 mm : 14 m", 3, 7000)]
    [InlineData("1:50", 1, 50)]
    public async Task AScaleWrittenInItsOwnUnitsNeedsNoneFromTheDocument(string text, int paper, int model)
        => Assert.Equal((new BigInteger(paper), new BigInteger(model)), (await RhinoHost.RunAsync(UnitText.ParseScale(text, LengthUnit.None))).Terms);

    [Theory]
    [InlineData("0:1")]
    [InlineData("1:0")]
    [InlineData("-1:2")]
    [InlineData("1:2:3")]
    [InlineData("1")]
    [InlineData("1:")]
    [InlineData("1:2\0x")]
    [InlineData("1 mm = 2 m trailing")]
    public async Task MalformedScaleTextFailsAsUnreadable(string text) => await Expect.FailReasonAsync(UnitText.ParseScale(text, LengthUnit.Millimeters), RhinoReason.Unreadable);
}
