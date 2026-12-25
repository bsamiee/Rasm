using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClosestTests {
    [Fact]
    public void TheClosestStationClampsToTheSegmentAndUsesItsOwnParameterDomain()
        => ModelGrid.Point.Select(ModelGrid.Size, ModelGrid.Fraction, ModelGrid.Size)
            .Sample(static (origin, width, fraction, height) => {
                using LineCurve line = new(new Line(origin, origin + width * Vector3d.XAxis), -5d, 3d);
                double station = 2d * fraction - 0.5d;
                double nearest = double.Clamp(station, 0d, 1d);
                Point3d query = origin + station * width * Vector3d.XAxis + height * Vector3d.ZAxis;
                ClosestPoint closest = Assert.Single(Closest.Foot(line, query, None).ThrowIfFail().ToSeq());
                RhinoHost.PointsClose(origin + nearest * width * Vector3d.XAxis, closest.Point, ModelGrid.Model.Absolute);
                Assert.Equal(8d * nearest - 5d, Assert.Single(closest.Parameters), ModelGrid.Model.Absolute);
                Assert.Equal(1, Vector3d.XAxis.IsParallelTo(Assert.Single(closest.Tangent.ToSeq()), ModelGrid.Model.Angle));
            });

    [Fact]
    public void PointCloudSearchIncludesAPointExactlyAtTheDistanceLimit()
        => ModelGrid.NearTolerance(ModelGrid.Model.Absolute).Select(ModelGrid.Point).Sample(static (distance, origin) => {
            using PointCloud cloud = new();
            cloud.Add(origin + new Vector3d(0, 0, 40), Vector3d.YAxis);
            cloud.Add(origin, Vector3d.XAxis);
            Point3d query = origin + distance * Vector3d.ZAxis;
            double limit = double.Abs(query.Z - origin.Z);

            Assert.True(Closest.Foot(cloud, query, Some(double.BitDecrement(limit))).ThrowIfFail().IsNone);
            ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(limit)).ThrowIfFail().ToSeq());
            Assert.Equal(origin, found.Point);
            ComponentIndex component = Assert.Single(found.Component.ToSeq());
            Assert.Equal((ComponentIndexType.PointCloudPoint, 1), (component.ComponentIndexType, component.Index));
            Assert.Equal(Vector3d.XAxis, Assert.Single(found.Normal.ToSeq()));
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CurveSearchReturnsTheWinningCandidateAndBothClosestPoints() {
        using LineCurve source = new(new Point3d(0, 0, 0), new Point3d(10, 0, 0));
        using LineCurve farther = new(new Point3d(8, 5, 9), new Point3d(8, 5, 12));
        using LineCurve closer = new(new Point3d(3, 0, 2), new Point3d(3, 0, 4));
        Seq<GeometryBase> candidates = [farther, closer];

        ClosestPair found = Assert.Single((await RhinoHost.RunAsync(new Closest.ToAny(candidates).Run(source))).ToSeq());

        Assert.Equal(Some(1), found.Candidate);
        RhinoHost.PointsClose(new Point3d(3, 0, 0), found.OnSubject.Point, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(3, 0, 2), found.OnOther.Point, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    public async Task AnInvalidDistanceLimitCannotSilentlyBecomeAnUnboundedSearch(double limit) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        _ = await Expect.FailReasonAsync(new Closest.ToPoint(new Point3d(2, 0, 1)) { Within = Some(limit) }.Run(line), RhinoReason.OutOfRange);
    }

    [Fact]
    public void DistanceIsZeroOnTheBoundaryAloneWhateverBoundsTheInterior()
        => ModelGrid.Frame.Select(Gen.OneOf(0d, 0.1, 0.5, 1d, 2d, 1000d), Gen.Bool).Sample(static (placement, multiple, inside) => {
            using Brep solid = new Box(placement, new Interval(-8, 8), new Interval(-6, 6), new Interval(-4, 4)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-8, -6, -4, 8, 6, 4), 1, 1, 1);
            Assert.NotNull(solid);
            Assert.NotNull(mesh);
            using Curve outline = new Rectangle3d(placement, new Interval(-8, 8), new Interval(-6, 6)).ToNurbsCurve();
            double x = 8d + (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            Point3d world = placement.PointAt(x, 1d);
            double planar = double.Max(double.Abs(x) - 8d, -5d);
            double spatial = double.Max(planar, -4d);
            Assert.Equal(spatial, Interior.Solid.Validated(solid).ThrowIfFail().Distance(ModelGrid.Model, world).ThrowIfFail(), RhinoMath.ZeroTolerance);
            Assert.Equal(spatial, Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, new Point3d(x, 1, 0)).ThrowIfFail(), RhinoMath.ZeroTolerance);
            Assert.Equal(planar, Interior.Planar.Validated(outline, placement).ThrowIfFail().Distance(ModelGrid.Model, world).ThrowIfFail(), RhinoMath.ZeroTolerance);
        });

    [Fact]
    public void AValidatedInteriorFollowsItsGeometryThroughATranslation() {
        BoundingBox bounds = new(0, 0, 0, 2, 4, 6);
        using Brep solid = new Box(bounds).ToBrep();
        Assert.NotNull(solid);
        using Mesh mesh = Mesh.CreateFromBox(bounds, 1, 1, 1);
        Assert.NotNull(mesh);
        Interior[] interiors = [Interior.Solid.Validated(solid).ThrowIfFail(), Interior.Closed.Validated(mesh).ThrowIfFail()];
        Vector3d move = new(10, 0, 0);
        Assert.True(solid.Translate(move));
        Assert.True(mesh.Translate(move));
        Assert.All(interiors, interior => {
            Assert.Equal(PointContainment.Inside, interior.Contains(ModelGrid.Model, bounds.Center + move).ThrowIfFail());
            Assert.Equal(-1d, interior.Distance(ModelGrid.Model, bounds.Center + move).ThrowIfFail(), RhinoMath.ZeroTolerance);
        });
    }
}
