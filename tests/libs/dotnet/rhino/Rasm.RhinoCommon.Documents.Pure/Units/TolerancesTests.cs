using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TolerancesTests {
    public static TheoryData<double, double, double> AcceptedToleranceLimits
        => [
        (double.Epsilon, double.Epsilon, double.Epsilon),
        (double.MaxValue, Math.BitDecrement(1d), Math.PI),
    ];

    [Theory]
    [MemberData(nameof(AcceptedToleranceLimits))]
    public void TolerancesKeepValuesJustInsideTheirLimits(double absolute, double relative, double angle)
        => Assert.Equal((absolute, relative, angle), Tolerances.Validated(absolute, relative, angle)
            .Map(static held => (held.Absolute, held.Relative, held.Angle)).ThrowIfFail());

    public static TheoryData<double, double, double> RejectedToleranceLimits
        => [
        .. Seq(0d, -double.Epsilon, double.NaN, double.PositiveInfinity, double.NegativeInfinity)
            .Bind(static value => Seq((value, 0.01d, 0.1d), (0.01d, value, 0.1d), (0.01d, 0.01d, value))),
        (0.01d, 1d, 0.1d),
        (0.01d, 0.01d, Math.BitIncrement(Math.PI)),
    ];

    [Theory]
    [MemberData(nameof(RejectedToleranceLimits))]
    public void TolerancesRejectOutOfDomainAndNonFiniteValues(double absolute, double relative, double angle)
        => _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);

    [Fact]
    public void ScalingCarriesTheDistanceAloneToAnotherUnit()
        => Assert.Equal((0.25d, 0.02d, 0.1d), Tolerances.Validated(0.5d, 0.02d, 0.1d).Bind(static held => held.Scaled(0.5d))
            .Map(static held => (held.Absolute, held.Relative, held.Angle)).ThrowIfFail());

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void ScalingByNoFiniteSizeIsRefused(double factor)
        => _ = Expect.FailedReason(Tolerances.Validated(0.5d, 0.02d, 0.1d).Bind(held => held.Scaled(factor)), RhinoReason.OutOfRange);
}
