using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnitTextTests {
    private static readonly Gen<(string Text, double Millimeters)> s_suffixed = Gen.OneOf(("mm", 1d), ("cm", 10d), ("m", 1000d), ("in", 25.4d), ("ft", 304.8d));
    private static readonly LengthUnit s_custom = LengthUnit.FromCustomUnitSystem("brick module", 0.25d);

    // --- [LENGTHS]

    [CulturedFact(["en-US", "de-DE"])]
    public Task ASuffixDeterminesPhysicalLengthEvenWhenTheDocumentUsesAnotherUnit()
        => s_suffixed.Select(Gen.OneOf(LengthUnit.Millimeters, LengthUnit.Feet, LengthUnit.Meters, s_custom), Gen.Int[1, 1_000_000])
            .SampleAsync(static async (suffix, space, steps) => {
                double expected = steps * suffix.Millimeters;
                UnitsNet.Length parsed = await RhinoHost.RunAsync(UnitText.ParseLength(string.Create(CultureInfo.InvariantCulture, $"{steps}{suffix.Text}"), space));
                Assert.Equal(expected, parsed.Millimeters.ToDouble(), RhinoMath.SqrtEpsilon * expected);

                UnitsNet.Length custom = await RhinoHost.RunAsync(UnitText.ParseLength(string.Create(CultureInfo.InvariantCulture, $"{steps} {s_custom.DisplaySymbol}"), s_custom));
                Assert.Equal(steps * 250d, custom.Millimeters.ToDouble(), RhinoMath.SqrtEpsilon * steps * 250d);
            });

    [Fact]
    public Task AUnitlessInputRejectsLengthsWithExplicitUnits()
        => s_suffixed.Select(Gen.Int[1, 1_000_000]).SampleAsync(static async (suffix, steps) => {
            string text = string.Create(CultureInfo.InvariantCulture, $"{steps}{suffix.Text}");
            await Expect.FailReasonAsync(UnitText.ParseLength(text, LengthUnit.None), RhinoReason.Unreadable);
        });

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
    public async Task ALengthWrittenForAPersianReaderIsReadBackAsTheSameLength() {
        DocumentUnits units = DocumentUnits.Validated(LengthUnit.Millimeters, ModelGrid.Model, DistanceDisplayMode.Decimal, 2).ThrowIfFail();
        UnitsNet.Length length = UnitsNet.Length.FromMillimeters(1234.25m);
        string text = units.Format(length, culture: CultureInfo.GetCultureInfo("fa"));

        Assert.Equal("۱۲۳۴٫۲۵ mm", text);
        Assert.Equal(length, await RhinoHost.RunAsync(UnitText.ParseLength(text, LengthUnit.Meters)));
    }

    // --- [ANGLES]

    [Fact]
    public async Task AnAngleIgnoresSurroundingWhitespaceButCannotDiscardTrailingText() {
        Assert.Equal(90d, (await RhinoHost.RunAsync(UnitText.ParseAngle("  90° \t"))).Degrees.ToDouble(), RhinoMath.SqrtEpsilon);
        await Expect.FailReasonAsync(UnitText.ParseAngle("90° extra"), RhinoReason.Unreadable);
    }

    // --- [SCALES]

    [CulturedFact(["en-US", "de-DE"])]
    public Task MixedUnitScalesPreservePhysicalProportionsInLowestTerms()
        => Gen.Int[1, 1000].Select(Gen.Int[1, 1000], Gen.Int[2, 50], Gen.OneOf(":", "=")).SampleAsync(static async (paper, model, factor, separator) => {
            string text = string.Create(CultureInfo.InvariantCulture, $"{paper * factor} mm {separator} {model * factor} m");
            (BigInteger numerator, BigInteger denominator) = (await RhinoHost.RunAsync(UnitText.ParseScale(text, LengthUnit.Millimeters))).Terms;
            Assert.Equal(denominator * paper, numerator * model * 1000);
            Assert.Equal(BigInteger.One, BigInteger.GreatestCommonDivisor(numerator, denominator));
            Assert.True(numerator.Sign > 0);
        });

    [Theory]
    [InlineData("1/4\" = 1'-0\"", 48)]
    [InlineData("1 1/2\"=1'-0\"", 8)]
    [InlineData("1\" = 5'-4\"", 64)]
    public async Task AScaleWrittenInItsOwnUnitsNeedsNoneFromTheDocument(string text, int model)
        => Assert.Equal((BigInteger.One, new BigInteger(model)), (await RhinoHost.RunAsync(UnitText.ParseScale(text, LengthUnit.None))).Terms);

    [Theory]
    [InlineData("1:0")]
    [InlineData("0:1")]
    [InlineData("1:2:3")]
    [InlineData("1 junk:1")]
    [InlineData("1\0:2")]
    [InlineData("1:2\0x")]
    [InlineData("1 mm = 2 m trailing")]
    [InlineData("-1:2")]
    [InlineData("1:")]
    [InlineData(":1")]
    [InlineData("1")]
    public async Task MalformedScaleTextFailsAsUnreadable(string text) => await Expect.FailReasonAsync(UnitText.ParseScale(text, LengthUnit.Millimeters), RhinoReason.Unreadable);
}
