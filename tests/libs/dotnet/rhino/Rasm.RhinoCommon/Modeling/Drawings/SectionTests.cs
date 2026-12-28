using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Drawings;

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
        using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 4, 8, 6, 14).ToBrep());
        DrawingSubject subject = new(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, [subject]));
        Seq<(double Area, Point3d Center)> profiles = await RhinoHost.RunAsync(
            MassMeasure.Area.Measure(ModelGrid.Model, result.Geometry, static profile => (profile.Area, profile.Centroid)));
        Assert.Equal(Seq(1, 0, 1), result.Cuts.Map(static cut => cut.Profiles.Count));
        Assert.All(result.Cuts.Bind(static cut => cut.Profiles), static profile => Assert.Equal((1, 0), (profile.Curves.Count, profile.Points.Count)));
        Assert.All(profiles.Zip(Seq(21d, 17d)), static row => {
            Assert.Equal(48d, row.First.Area, 28d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(21, -6, row.Second), row.First.Center, ModelGrid.Model.Absolute);
        });
        Assert.Equal(new Point3d(0, 0, 4), box.GetBoundingBox(accurate: true).Min);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ADocumentTrimMovesSectionStationsToRhinosThreadEvenWithADetachedPathAndSubject() {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4));
        using Brep sheet = Assert.IsType<Brep>(plane.ToBrep());
        using LineCurve path = new(new Line(new Point3d(0, 2, 0), new Point3d(8, 2, 0)), 0d, 8d);
        Spacing spacing = new Spacing.Stations(CurveMeasure.Parameter, Seq(4d).Map(static parameter => {
            Assert.True(RhinoApp.IsOnMainThread);
            return parameter;
        }));
        Fin<SectionShapes> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(sheet))
            let rail = new Rail.Surface(path, Assert.IsType<Brep>(doc.Objects.FindGeometry(id)).Trims[0])
            from started in Session.Detached(new Section(new FrameArray.Along(rail, spacing)).Run(ModelGrid.Model, [new DrawingSubject(sheet)]))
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

    [Fact]
    public async Task ABrickInsideTwoBlocksIsCutAndDrawnWhereItStands() {
        using Brep brick = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 4, 2, 1).ToBrep());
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
        Seq<HiddenLine> behind = Assert.Single(cut.Background).Lines.Lines.Filter(static line => line.Subject is 1);
        Assert.NotEmpty(behind);
        Assert.All(behind, line => Assert.True(line.Behind.IsSome));
        Assert.Equal(2.5d, behind.Choose(static line => line.Behind).Map(static span => span.T0).Min(double.PositiveInfinity), ModelGrid.Model.Absolute);

        static Guid Defined(RhinoDoc doc, string name, GeometryBase part) => doc.InstanceDefinitions[doc.InstanceDefinitions.Add(name, "", Point3d.Origin, [part])].Id;
    }
}
