using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TolerancesTests {
    [Fact]
    public void TolerancesReachTheLargestValuesRhinoTakes()
        => Assert.Equal((double.MaxValue, Math.BitDecrement(1d), Math.PI), Tolerances.Validated(double.MaxValue, Math.BitDecrement(1d), Math.PI)
            .Map(static held => (held.Absolute, held.Relative, held.Angle)).ThrowIfFail());

    public static TheoryData<double, double, double> Refused
        => [
        .. Seq(0d, double.NaN, double.PositiveInfinity).Bind(static value => Seq((value, 0.01d, 0.1d), (0.01d, value, 0.1d), (0.01d, 0.01d, value))),
        (0.01d, 1d, 0.1d),
        (0.01d, 0.01d, Math.BitIncrement(Math.PI)),
    ];

    [Theory]
    [MemberData(nameof(Refused))]
    public void TolerancesPastWhatRhinoTakesAreRefused(double absolute, double relative, double angle)
        => Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);
}
