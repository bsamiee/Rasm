using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SectionTests {
    [Fact]
    public async Task CloudCannotBypassItsSectionSpecificSettings() {
        using PointCloud cloud = new([Point3d.Origin]);

        _ = await Expect.FailReasonAsync(new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, new SectionSubject.Shape(cloud)), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ASingularPlacementCannotFlattenTheSubjectIntoTheCutPlane() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        SectionSubject.Shape placed = new(sheet) { Xform = Transform.PlanarProjection(Plane.WorldXY) };
        _ = await Expect.FailReasonAsync(new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, placed), RhinoReason.Declined);
    }

    [Fact]
    public async Task ASectionMissKeepsItsSlotBetweenTwoCutsOfATranslatedBox() {
        using Brep box = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(box);
        SectionSubject subject = new SectionSubject.Shape(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, subject));
        Assert.Equal(3, result.Cuts.Count);
        Assert.Empty(result.Cuts[1].Curves);
        Assert.All(result.Cuts, static cut => Assert.Empty(cut.Points));
        Assert.All(Seq(0, 2), index => {
            Curve curve = Assert.Single(result.Cuts[index].Curves);
            using AreaMassProperties area = AreaMassProperties.Compute(curve) ?? throw NotNullException.ForNullValue();
            Assert.NotNull(area);
            Assert.Equal(48d, area.Area, 28d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(21, -6, planes[index].OriginZ), area.Centroid, ModelGrid.Model.Absolute);
        });
        Assert.Equal(new Point3d(0, 0, 4), box.GetBoundingBox(accurate: true).Min);
    }

    [Fact]
    public async Task AFittedScanUsesTheSliceInCloudCoordinatesAndReturnsTheRingInWorldCoordinates() {
        const double Radius = 5d;
        double error = ModelGrid.Model.Absolute;
        using PointCloud cloud = new();
        cloud.AddRange(from layer in Enumerable.Range(-2, 5)
                       from step in Enumerable.Range(0, 720)
                       let angle = step * double.Tau / 720d
                       let distance = (layer is 0 ? Radius : 2d * Radius) + error * double.Sin(7d * angle) / 5d
                       select new Point3d(distance * double.Cos(angle), distance * double.Sin(angle), 5d + layer * 0.25));
        Plane frame = new(new Point3d(17, -3, 9), Vector3d.YAxis, Vector3d.ZAxis);
        Plane slice = new(frame.PointAt(0, 0, 5), frame.XAxis, frame.YAxis);
        SectionSubject.Cloud scan = new(cloud) {
            Xform = Transform.PlaneToPlane(Plane.WorldXY, frame),
            Form = new CloudSection.Fitted(Slab: 0.1, Spacing: 0.05),
        };
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through([slice])).Run(ModelGrid.Model, scan));
        Curve ring = Assert.Single(Assert.Single(result.Cuts).Curves);
        Assert.True(ring.IsClosed);
        Assert.Equal(double.Tau * Radius, ring.GetLength(), double.Tau * 2d * error);
        Assert.All(Enumerable.Range(0, 96), index => {
            Point3d point = ring.PointAtNormalizedLength(index / 96d);
            Assert.InRange(double.Abs(slice.DistanceTo(point)), 0d, error);
            Assert.Equal(Radius, point.DistanceTo(slice.Origin), 2d * error);
        });
    }
}
