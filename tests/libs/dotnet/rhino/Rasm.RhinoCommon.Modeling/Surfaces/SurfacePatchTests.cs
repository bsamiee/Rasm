using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfacePatchTests {
    [Fact]
    public async Task ACurveCrossingBothNetworkFamiliesReportsASortingFailure() {
        using LineCurve lower = new(new Point3d(-2, 1, 0), new Point3d(8, 1, 0));
        using LineCurve upper = new(new Point3d(-2, 4, 0), new Point3d(8, 4, 0));
        using LineCurve left = new(new Point3d(2, -2, 0), new Point3d(2, 8, 0));
        using LineCurve right = new(new Point3d(5, -2, 0), new Point3d(5, 8, 0));
        using LineCurve diagonal = new(new Point3d(-2, -2, 0), new Point3d(8, 8, 0));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new SurfacePatch.Network().Run(ModelGrid.Model, [lower, upper, left, right, diagonal]), RhinoReason.Declined);
        Assert.Equal(new Finding.Code(NetworkFailure.Sorting), Assert.Single(fault.Findings));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AVariationalPatchPassesThroughItsInteriorCurveAndSaysHowClosely() {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, 6, 4).ToPolyline());
        using ArcCurve ridge = new(new Arc(new Point3d(1, 2, 0), new Point3d(3, 2, 1), new Point3d(5, 2, 0)));
        SurfacePatch.Variational patch = new() { Inner = [ridge], InternalTolerance = Some(ModelGrid.Model.Absolute) };
        using Shapes<Brep> made = await RhinoHost.RunAsync(patch.Run(ModelGrid.Model, [boundary]));
        RhinoHost.PointsClose(new Point3d(3, 2, 1), Assert.Single(made.Values).ClosestPoint(new Point3d(3, 2, 1)), ModelGrid.Model.Absolute);
        Assert.True(Assert.Single(made.Findings.OfType<Finding.Smoothness>()).Result.G0Int);
    }
}
