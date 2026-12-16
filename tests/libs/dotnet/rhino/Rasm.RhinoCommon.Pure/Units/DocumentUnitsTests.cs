using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DocumentUnitsTests {

    // --- [DISPLAY]

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, -1)]
    [InlineData(DistanceDisplayMode.Fractional, 9)]
    public void DocumentUnitsRejectOutOfRangePrecision(DistanceDisplayMode display, int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(DocumentUnits.Validated(default, valid, display, precision), RhinoReason.OutOfRange);
    }

    [Fact]
    public void DocumentUnitsRejectAnUnknownDisplayAsUnsupported() {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(DocumentUnits.Validated(default, valid, (DistanceDisplayMode)99, 4), RhinoReason.Unsupported);
    }

    // --- [RESOLUTION]

    [Fact]
    public void FractionalPrecisionHalvesAnInchForEveryDigit()
        => Gen.Int[0, 8].Select(Gen.Bool).Sample(static (precision, inFeet) => {
            Tolerances tolerance = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
            DistanceDisplayMode display = inFeet ? DistanceDisplayMode.FeetInches : DistanceDisplayMode.Fractional;
            DocumentUnits units = DocumentUnits.Validated(default, tolerance, display, precision).ThrowIfFail();

            Assert.Equal(1d, Math.ScaleB(units.Resolution.Length.Inches.ToDouble(), precision), precision: 12);
        });

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => _ = Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);
}
