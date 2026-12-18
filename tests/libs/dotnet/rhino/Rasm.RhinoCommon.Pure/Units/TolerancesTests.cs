using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TolerancesTests {
    public static TheoryData<double, double, double> RejectedToleranceLimits
        => [
        .. Seq(0d, -double.Epsilon, double.NaN, double.PositiveInfinity, double.NegativeInfinity)
            .Bind(static value => Seq((value, 0.01d, 0.1d), (0.01d, value, 0.1d), (0.01d, 0.01d, value))),
        (0.01d, 1d, 0.1d),
        (0.01d, 0.01d, Math.BitIncrement(Math.PI)),
    ];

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

    [Theory]
    [MemberData(nameof(RejectedToleranceLimits))]
    public void TolerancesRejectOutOfDomainAndNonFiniteValues(double absolute, double relative, double angle)
        => _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);
}
