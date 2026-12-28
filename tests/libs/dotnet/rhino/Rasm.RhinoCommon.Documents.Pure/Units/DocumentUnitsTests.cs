using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentUnitsTests {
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

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => _ = Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);
}
