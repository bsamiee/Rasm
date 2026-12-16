using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class DrawingsTests {
    [Fact]
    public async Task ATranslatedOccluderSplitsOneSourceLineIntoVisibleAndHiddenLengths() {
        using ViewportInfo top = new();
        using Brep box = new Box(new BoundingBox(2, -1, 1, 6, 1, 3)).ToBrep();
        using LineCurve line = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        DrawingSubject occluder = new(box) { Xform = Transform.Translation(-4, 0, 0) };
        using HiddenLineShapes drawing = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }
            .Run(ModelGrid.Model, [occluder, new DrawingSubject(line)]));
        int[] parts = [.. Enumerable.Range(0, drawing.Values.Count).Where(index => drawing.Lines[index].Subject == Some(1))];
        int hidden = Assert.Single(parts, index => drawing.Lines[index].Visibility == HiddenLineDrawingSegment.Visibility.Hidden);
        Assert.Equal(4d, drawing.Values[hidden].GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, parts.Where(index => drawing.Lines[index].Visibility == HiddenLineDrawingSegment.Visibility.Visible)
            .Sum(index => drawing.Values[index].GetLength()), ModelGrid.Model.Absolute);
        Assert.Single(parts.Select(index => drawing.Parents[index]).Distinct());
        Assert.All(parts, index => Assert.Contains(drawing.Parents[index], drawing.Partitions.Keys));
        Point3d middle = drawing.Values[hidden].PointAtNormalizedLength(0.5d);
        Point3d origin = drawing.WorldToDrawing * Point3d.Origin;
        RhinoHost.PointsClose(new Point3d(origin.X, origin.Y, 0), middle, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ARepeatedClipDoesNotShiftTheFaultPastTheDistinctPlaneTable() {
        using ViewportInfo top = new();
        using LineCurve line = new(Point3d.Origin, new Point3d(6, 0, 0));
        DrawingSubject first = new(line) { Clips = [Plane.WorldYZ] };
        DrawingSubject second = new(line) { Clips = [Plane.WorldYZ, Plane.Unset] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new HiddenLines(top).Run(ModelGrid.Model, [first, second]), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ASpheresApparentContourMovesTowardAFiniteEye(bool perspective) {
        Point3d center = new(7, -3, 2);
        using Brep sphere = new Sphere(center, 5d).ToBrep();
        SilhouetteEye eye = perspective ? center + 13d * Vector3d.ZAxis : -Vector3d.ZAxis;
        using SilhouetteShapes result = await RhinoHost.RunAsync(new SilhouetteCurves.Seen(eye, SilhouetteType.Tangent).Run(ModelGrid.Model, sphere));
        double radius = perspective ? 60d / 13d : 5d;
        double height = center.Z + (perspective ? 25d / 13d : 0d);
        Assert.Equal(double.Tau * radius, result.Values.Sum(static curve => curve.GetLength()), double.Tau * ModelGrid.Model.Absolute);
        Assert.Equal(result.Values.Count, result.Kinds.Count);
        Assert.All(result.Values, (curve, index) => {
            Assert.Equal(SilhouetteType.Tangent, result.Kinds[index].Kind);
            BoundingBox bounds = curve.GetBoundingBox(accurate: true);
            Assert.Equal(height, bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(height, bounds.Max.Z, ModelGrid.Model.Absolute);
        });
    }
}
