using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                Assert.Equal(1, Vector3d.XAxis.IsParallelTo(Assert.Single(closest.Normal.ToSeq()), ModelGrid.Model.Angle));
            });

    [Fact]
    public void PointCloudSearchIncludesAPointExactlyAtTheDistanceLimit()
        => ModelGrid.NearTolerance(ModelGrid.Model.Absolute).Select(ModelGrid.Point).Sample(static (distance, origin) => {
            using PointCloud cloud = new();
            cloud.Add(origin + new Vector3d(0, 0, 40), Vector3d.YAxis);
            cloud.Add(origin, Vector3d.XAxis);
            Point3d query = origin + distance * Vector3d.ZAxis;
            double limit = query.DistanceTo(origin);

            ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(limit)).ThrowIfFail().ToSeq());
            Assert.Equal(origin, found.Point);
            ComponentIndex component = Assert.Single(found.Component.ToSeq());
            Assert.Equal((ComponentIndexType.PointCloudPoint, 1), (component.ComponentIndexType, component.Index));
            Assert.Equal(Vector3d.XAxis, Assert.Single(found.Normal.ToSeq()));
        });

    [Fact]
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
            static double Signed(Point3d point, Vector3d half) {
                Vector3d excess = new(double.Abs(point.X) - half.X, double.Abs(point.Y) - half.Y, double.Abs(point.Z) - half.Z);
                return new Vector3d(double.Max(excess.X, 0d), double.Max(excess.Y, 0d), double.Max(excess.Z, 0d)).Length
                    + double.Min(double.Max(excess.X, double.Max(excess.Y, excess.Z)), 0d);
            }

            double offset = (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            Vector3d half = new(8d, 6d, 4d);
            using Brep solid = new Box(placement, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y), new Interval(-half.Z, half.Z)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-half.X, -half.Y, -half.Z, half.X, half.Y, half.Z), 1, 1, 1);
            using Curve outline = new Rectangle3d(placement, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y)).ToNurbsCurve();
            Point3d local = new(half.X + offset, 1d, 0d);
            double tolerance = Math.Max(RhinoMath.ZeroTolerance, 0.01 * Math.Abs(offset));
            Assert.Equal(Signed(local, half), Interior.Solid.Validated(solid).ThrowIfFail()
                .Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y, local.Z)).ThrowIfFail(), tolerance);
            Assert.Equal(Signed(local, half), Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, local).ThrowIfFail(), tolerance);
            Assert.Equal(Signed(local, half with { Z = double.PositiveInfinity }), Interior.Planar.Validated(outline, placement).ThrowIfFail()
                .Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y)).ThrowIfFail(), tolerance);
        });
}
