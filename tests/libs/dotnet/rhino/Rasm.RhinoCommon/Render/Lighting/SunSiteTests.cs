using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Lighting;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Lighting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SunSiteTests {
    [Fact]
    public async Task AnnualPathsCloseWhenAlwaysLitAndClipAtBothSeasonalHorizonCrossings() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(50d, 0d).ThrowIfFail(), UnitsNet.Angle.FromDegrees(Quantities.Exact(90d)), Offset.Zero, None).ThrowIfFail();
        Sphere dome = new(new Point3d(11d, -7d, 3d), 12d);
        SunPaths paths = await RhinoHost.RunAsync(SunPaths.Of(site, 2024, dome).OnMainThread);

        Assert.Equal(24, paths.Analemmas.Count);
        Assert.Empty(paths.Analemmas[LocalTime.Midnight]);
        Seq<Point3d> noon = Assert.Single(paths.Analemmas[new LocalTime(12, 0)]);
        Assert.Equal(366 + 1, noon.Count);
        Assert.Equal(noon[0], noon[^1]);
        Assert.All(noon, point => Assert.Equal(dome.Radius, point.DistanceTo(dome.Center), RhinoMath.SqrtEpsilon));
        Assert.Equal(90d - 50d + 23.44d, double.RadiansToDegrees(double.Asin((noon.AsEnumerable().Max(static point => point.Z) - dome.Center.Z) / dome.Radius)), 0.05d);

        Seq<Seq<Point3d>> six = paths.Analemmas[new LocalTime(6, 0)];
        Assert.NotEmpty(six);
        Assert.All(six, arc => {
            Assert.True(arc.Count > 2);
            Assert.All(Seq(arc[0], arc[^1]), end => Assert.Equal(dome.Center.Z, end.Z, RhinoMath.ZeroTolerance));
            Assert.All(arc.Skip(1).Take(arc.Count - 2), point => Assert.True(point.Z > dome.Center.Z));
        });

        Assert.NotEmpty(paths.Faces);
        Assert.Equal(dome.Center.Z, paths.Vertices.AsEnumerable().Min(static point => point.Z), RhinoMath.ZeroTolerance);
        using Mesh covered = await RhinoHost.RunAsync(paths.ToMesh());
        Assert.True(covered.IsValidWithLog(out string log), log);
        Assert.Equal(paths.Faces.Count, covered.Faces.Count);
    }

    [Fact]
    public async Task InvalidDomeIsRefusedBeforeSamplingTheYear() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(0d, 0d).ThrowIfFail(), UnitsNet.Angle.FromDegrees(Quantities.Exact(0d)), Offset.Zero, None).ThrowIfFail();
        _ = await Expect.FailReasonAsync(SunPaths.Of(site, 2024, new Sphere(Point3d.Origin, 0d)).OnMainThread, RhinoReason.Invalid);
    }
}
