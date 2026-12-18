using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SurfacePatchTests {

    // --- [NETWORKS]

    [Fact]
    public async Task ACurveCrossingBothNetworkFamiliesReportsASortingFailure() {
        using LineCurve lower = new(new Point3d(-2, 1, 0), new Point3d(8, 1, 0));
        using LineCurve upper = new(new Point3d(-2, 4, 0), new Point3d(8, 4, 0));
        using LineCurve left = new(new Point3d(2, -2, 0), new Point3d(2, 8, 0));
        using LineCurve right = new(new Point3d(5, -2, 0), new Point3d(5, 8, 0));
        using LineCurve diagonal = new(new Point3d(-2, -2, 0), new Point3d(8, 8, 0));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new SurfacePatch.Network().Run(ModelGrid.Model, [lower, upper, left, right, diagonal]), RhinoReason.Declined);
        Finding.Code code = Assert.IsType<Finding.Code>(Assert.Single(fault.Findings));
        Assert.Equal(NetworkFailure.Sorting, Assert.IsType<NetworkFailure>(code.Value));
    }

    // --- [VARIATIONAL_PATCHES]

    [Fact]
    public async Task AVariationalPatchRefusesAnUnknownDomainConstruction() {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, 6, 4).ToPolyline());
        const RhinoVariationalDomain Unknown = (RhinoVariationalDomain)int.MaxValue;
        SurfacePatch.Variational patch = new() { Domain = Some(Unknown) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, [boundary]), RhinoReason.Unsupported);
        Assert.Equal(Unknown, Assert.IsType<RhinoVariationalDomain>(fault.Subject));
    }
}
