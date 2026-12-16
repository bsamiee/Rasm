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

    [Theory]
    [MemberData(nameof(RejectedToleranceLimits))]
    public void TolerancesRejectOutOfDomainAndNonFiniteValues(double absolute, double relative, double angle)
        => _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);
}
