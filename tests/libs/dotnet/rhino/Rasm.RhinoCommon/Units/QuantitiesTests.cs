using CsCheck;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.UI;
using UnitsNet;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QuantitiesTests {
    [Fact]
    public void ANumberKeepsTheDecimalItWasWrittenAs() => Assert.Equal(QuantityValue.FromTerms(51, 10), Quantities.Exact(5.1d));

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public void ANonFiniteDistanceIsInvalid(double distance)
        => _ = Expect.FailedReason(Quantities.TryFrom(distance, LengthUnit.Meters), RhinoReason.Invalid);

    [Fact]
    public void PrecisionAndDisplayAreCheckedBeforeConversion() {
        _ = Expect.FailedReason(Resolution.Validated(DistanceDisplayMode.Decimal, -1, LengthUnit.Meters), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Resolution.Validated((DistanceDisplayMode)int.MaxValue, 0, LengthUnit.Meters), RhinoReason.Unsupported);
    }

    [Fact]
    public void AModelNumberSurvivesTheTripThroughAPhysicalLength()
        => Gen.Int[-1_000_000, 1_000_000].Select(Gen.OneOf(LengthUnit.Feet, LengthUnit.Inches, LengthUnit.Millimeters, LengthUnit.Yards, LengthUnit.None))
            .Sample(static (steps, unit) => Assert.Equal(steps / 1000d, Quantities.As(Quantities.From(steps / 1000d, unit), unit)));
}
