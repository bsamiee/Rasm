using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Drawings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SectionTests {
    [Fact]
    public async Task ASingularPlacementCannotFlattenTheSubjectIntoTheCutPlane() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        DrawingSubject placed = new(sheet) { Xform = Transform.PlanarProjection(Plane.WorldXY) };
        _ = await Expect.FailReasonAsync(new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, [placed]), RhinoReason.Invalid);
    }

    [Fact]
    public async Task ASectionMissKeepsItsSlotBetweenTwoCutsOfATranslatedBox() {
        using Brep box = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep();
        Assert.NotNull(box);
        DrawingSubject subject = new(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, [subject]));
        Assert.Equal(3, result.Cuts.Count);
        Assert.Empty(result.Cuts[1].Profiles);
        Assert.All(Seq(0, 2), index => {
            SectionProfile profile = Assert.Single(result.Cuts[index].Profiles);
            Assert.Empty(profile.Points);
            Curve curve = Assert.Single(profile.Curves);
            using AreaMassProperties? area = AreaMassProperties.Compute(curve);
            Assert.NotNull(area);
            Assert.Equal(48d, area.Area, 28d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(21, -6, planes[index].OriginZ), area.Centroid, ModelGrid.Model.Absolute);
        });
        Assert.Equal(new Point3d(0, 0, 4), box.GetBoundingBox(accurate: true).Min);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ADocumentTrimMovesSectionStationsToRhinosThreadEvenWithADetachedPathAndSubject() {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4));
        using Brep sheet = plane.ToBrep();
        Assert.NotNull(sheet);
        using LineCurve path = new(new Line(new Point3d(0, 2, 0), new Point3d(8, 2, 0)), 0d, 8d);
        Spacing spacing = new Spacing.Stations(CurveMeasure.Parameter, Seq(4d).Map(static parameter => {
            Assert.True(RhinoApp.IsOnMainThread);
            return parameter;
        }));
        Fin<SectionShapes> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(sheet))
            let owner = Assert.IsType<Brep>(doc.Objects.FindGeometry(id))
            let rail = new Rail(path) { Alignment = new Alignment.Surface(owner.Trims[0]) }
            let section = new Section(new FrameArray.Along(rail, spacing))
            from started in Session.Detached(section.Run(ModelGrid.Model, [new DrawingSubject(sheet)]))
            from finished in IO.liftAsync(() => started)
            select finished));
        using SectionShapes cuts = result.ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(4, 2, 0), Assert.Single(cuts.Cuts).Station.Frame.Origin, ModelGrid.Model.Absolute);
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

    // --- [REVISIONS]

    [Fact]
    public async Task MovingOneBrickCutsItAgainAndKeepsEveryOtherCurveOfTheSection() {
        using Brep brick = new Box(new BoundingBox(0, 0, 0, 4, 2, 1)).ToBrep();
        using Brep post = new Box(new BoundingBox(30, 0, -3, 34, 2, -1)).ToBrep();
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
            return [.. background.Values.Zip(background.Lines).Filter(row => row.Second.Name == name).Map(static row => row.First)];
        }
    }
}
