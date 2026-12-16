using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WallThicknessTests {

    // --- [LIMITS]

    [Fact]
    public async Task ThicknessAndAngleLimitsAreBothReportedWhenBothAreInvalid() {
        WallThickness measure = new(0d) { SharpAngle = Some(double.Pi + ModelGrid.Model.Angle) };
        Error failure = await measure.Run([]).RequireFailureAsync();

        Assert.Equal([0d, double.Pi + ModelGrid.Model.Angle],
            failure.Failures<Fault<RhinoReason>>().Filter(static fault => fault.Reason == Some(RhinoReason.OutOfRange))
                .Map(static fault => Assert.IsType<double>(fault.Subject)).Order());
    }
}
