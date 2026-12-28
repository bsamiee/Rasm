using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Documents.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentUnitsTests {
    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, -1)]
    [InlineData(DistanceDisplayMode.Fractional, 9)]
    public void DocumentUnitsRejectOutOfRangePrecision(DistanceDisplayMode display, int precision)
        => Expect.FailedReason(DocumentUnits.Validated(default, s_tolerances, display, precision), RhinoReason.OutOfRange);

    [Fact]
    public void DocumentUnitsRejectAnUnknownDisplayAsUnsupported()
        => Expect.FailedReason(DocumentUnits.Validated(default, s_tolerances, (DistanceDisplayMode)99, 4), RhinoReason.Unsupported);

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);
}
