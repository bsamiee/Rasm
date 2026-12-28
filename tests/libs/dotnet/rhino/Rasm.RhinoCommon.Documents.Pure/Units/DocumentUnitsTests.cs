using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentUnitsTests {
    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();

    [Theory]
    [InlineData(-1)]
    [InlineData(9)]
    public void APrecisionRhinoWouldIgnoreIsRefused(int precision)
        => Expect.FailedReason(DocumentUnits.Validated(default, s_tolerances, DistanceDisplayMode.Decimal, precision), RhinoReason.OutOfRange);

    [Fact]
    public void AnUnknownDisplayIsUnsupported()
        => Expect.FailedReason(DocumentUnits.Validated(default, s_tolerances, (DistanceDisplayMode)99, 4), RhinoReason.Unsupported);

    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void AResolutionWithoutAFiniteSizeIsRefused(double millimeters)
        => Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);
}
