using CsCheck;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using UnitsNet;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QuantitiesTests {
    [Fact]
    public void ANumberKeepsTheDecimalItWasWrittenAs() => Assert.Equal(QuantityValue.FromTerms(51, 10), Quantities.Exact(5.1d));

    [Fact]
    public void AModelNumberSurvivesTheTripThroughAPhysicalLength()
        => Gen.Int[-1_000_000, 1_000_000].Select(Gen.OneOf(LengthUnit.Feet, LengthUnit.Inches, LengthUnit.Millimeters, LengthUnit.Yards, LengthUnit.None))
            .Sample(static (steps, unit) => Assert.Equal(steps / 1000d, Quantities.As(Quantities.From(steps / 1000d, unit), unit)));
}
