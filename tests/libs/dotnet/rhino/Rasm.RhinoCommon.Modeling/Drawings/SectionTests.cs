using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Drawings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SectionTests {
    [Fact]
    public async Task ASectionMissKeepsItsSlotBetweenTwoCutsOfATranslatedBox() {
        using Brep box = new BoundingBox(0, 0, 4, 8, 6, 14).ToBrep();
        DrawingSubject subject = new(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, [subject]));
        Seq<(double Area, Point3d Center)> profiles = await RhinoHost.RunAsync(
            Modeling.Analysis.MassProperties.Area.Measure(ModelGrid.Model, result.Geometry, static profile => (profile.Area, profile.Centroid)));
        Assert.Equal(Seq(1, 0, 1), result.Cuts.Map(static cut => cut.Profiles.Count));
        Assert.All(profiles.Zip(Seq(21d, 17d)), static row => {
            Assert.Equal(48d, row.First.Area, 28d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(21, -6, row.Second), row.First.Center, ModelGrid.Model.Absolute);
        });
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
        DrawingSubject scan = new(cloud) { Xform = Transform.PlaneToPlane(Plane.WorldXY, frame) };
        Section section = new(new FrameArray.Through([slice])) { Clouds = new CloudSection.Fitted(Slab: 0.1, Spacing: 0.05) };
        using SectionShapes result = await RhinoHost.RunAsync(section.Run(ModelGrid.Model, [scan]));
        Curve ring = Assert.Single(Assert.Single(Assert.Single(result.Cuts).Profiles).Curves);
        Assert.True(ring.IsClosed);
        Assert.Equal(double.Tau * Radius, ring.GetLength(), double.Tau * 2d * error);
        Assert.All(Enumerable.Range(0, 96), index => {
            Point3d point = ring.PointAtNormalizedLength(index / 96d);
            Assert.InRange(double.Abs(slice.DistanceTo(point)), 0d, error);
            Assert.Equal(Radius, point.DistanceTo(slice.Origin), 2d * error);
        });
    }

    [Fact]
    public async Task ABrickInsideTwoBlocksIsCutAndDrawnWhereItStands() {
        using Brep brick = new BoundingBox(0, 0, 0, 4, 2, 1).ToBrep();
        Section section = new(new FrameArray.Through([new Plane(new Point3d(0, 0, 0.5), Vector3d.ZAxis)])) { Background = [SectionView.Direct] };
        using SectionShapes drawn = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            using InstanceReferenceGeometry laid = new(Defined(doc, "Brick", brick), Transform.Translation(10, 0, 0));
            DrawingSubject course = new(new InstanceReferenceGeometry(Defined(doc, "Course", laid), Transform.Translation(0, 5, 0))) { Definitions = doc };
            return section.Run(ModelGrid.Model, [course, course with { Xform = Transform.Translation(20, 0, -3) }]);
        }));
        SectionCut cut = Assert.Single(drawn.Cuts);
        BoundingBox outline = Assert.Single(Assert.Single(cut.Profiles).Curves).GetBoundingBox(accurate: true);
        RhinoHost.PointsClose(new Point3d(10, 5, 0.5), outline.Min, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(14, 7, 0.5), outline.Max, ModelGrid.Model.Absolute);
        Assert.Contains(1, Assert.Single(cut.Background).Lines.Lines.Map(static line => line.Subject));

        static Guid Defined(RhinoDoc doc, string name, GeometryBase part) => doc.InstanceDefinitions[doc.InstanceDefinitions.Add(name, "", Point3d.Origin, part)].Id;
    }

    // --- [REVISIONS]

    [Fact]
    public async Task MovingOneBrickCutsItAgainAndKeepsEveryOtherCurveOfTheSection() {
        using Brep brick = new BoundingBox(0, 0, 0, 4, 2, 1).ToBrep();
        using Brep post = new BoundingBox(30, 0, -3, 34, 2, -1).ToBrep();
        DrawingSubject moving = new(brick) { Name = "Brick" };
        DrawingSubject standing = moving with { Xform = Transform.Translation(10, 0, 0) };
        DrawingSubject beyond = new(post) { Name = "Post" };
        Section section = new(new FrameArray.Through([new Plane(new Point3d(0, 0, 0.5), Vector3d.ZAxis)])) { Background = [SectionView.Direct] };
        using SectionShapes drawn = await RhinoHost.RunAsync(section.Run(ModelGrid.Model, [moving, standing, beyond]));
        SectionCut before = Assert.Single(drawn.Cuts);
        Curve[] past = Lines(before, "Post");

        using SectionShapes updated = await RhinoHost.RunAsync(drawn.Updated(ModelGrid.Model,
            [moving with { Xform = Transform.Translation(3, 5, 0) }, standing, beyond]));

        SectionCut after = Assert.Single(updated.Cuts);
        Assert.Equal([(0, "Brick"), (1, "Brick")], after.Profiles.Map(static profile => (profile.Subject, profile.Name)).ToArray());
        RhinoHost.PointsClose(new Point3d(5, 6, 0.5), Assert.Single(after.Profiles[0].Curves).GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        Assert.Same(Assert.Single(before.Profiles[1].Curves), Assert.Single(after.Profiles[1].Curves));
        Assert.True(Assert.Single(before.Profiles[0].Curves).Disposed);
        Assert.NotEmpty(past);
        Assert.Equal<Curve>(past, Lines(after, "Post"), ReferenceEqualityComparer.Instance);

        static Curve[] Lines(SectionCut cut, string name) {
            HiddenLineShapes background = Assert.Single(cut.Background).Lines;
            return [.. background.Lines.Filter(line => line.Name == name).Map(static line => line.Curve)];
        }
    }
}
