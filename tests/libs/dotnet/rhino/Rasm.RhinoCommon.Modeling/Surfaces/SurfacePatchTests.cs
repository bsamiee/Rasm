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
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new SurfacePatch.Network().Run(ModelGrid.Model, [lower, upper, left, right, diagonal]), RhinoReason.Declined);
        Finding.Code code = Assert.IsType<Finding.Code>(Assert.Single(fault.Findings));
        Assert.Equal(NetworkFailure.Sorting, Assert.IsType<NetworkFailure>(code.Value));
    }

    [Fact]
    public async Task AVariationalPatchRefusesAnUnknownDomainConstruction() {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, 6, 4).ToPolyline());
        const RhinoVariationalDomain Unknown = (RhinoVariationalDomain)int.MaxValue;
        SurfacePatch.Variational patch = new() { Domain = Some(Unknown) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, [boundary]), RhinoReason.Unsupported);
        Assert.Equal(Unknown, Assert.IsType<RhinoVariationalDomain>(fault.Subject));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AVariationalPatchPassesThroughItsInteriorCurve() {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, 6, 4).ToPolyline());
        using ArcCurve ridge = new(new Arc(new Point3d(1, 2, 0), new Point3d(3, 2, 1), new Point3d(5, 2, 0)));
        SurfacePatch.Variational patch = new() { Inner = [ridge], InternalTolerance = Some(ModelGrid.Model.Absolute) };
        using Shapes<Brep> made = await RhinoHost.RunAsync(patch.Run(ModelGrid.Model, [boundary]));
        Point3d peak = new(3, 2, 1);
        Point3d closest = Assert.Single(made.Values).ClosestPoint(peak);
        Assert.True(closest.IsValid);
        RhinoHost.PointsClose(peak, closest, ModelGrid.Model.Absolute);
        Finding.Smoothness smoothness = Assert.Single(made.Findings.OfType<Finding.Smoothness>());
        Assert.True(smoothness.Result.G0Int);
    }
}
