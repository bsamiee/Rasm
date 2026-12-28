using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceStrokeTests {
    private static SurfaceStroke Drawn(params Seq<Point3d> places) => new(Guid.NewGuid(), places.Map(static at => new StrokePoint(at, -Vector3d.YAxis, 0.2, 1d)).Strict());

    [Fact]
    public Task ABrushTakenAroundACornerBendsAtTheArrisByTheShortestWay()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => DocumentUnits.Read(doc).Bind(units => IO.lift(() => {
            using Brep wall = new Box(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2), new Interval(0, 3)).ToBrep();
            using ObjRef reference = new(doc, doc.Objects.AddBrep(wall));
            PointMove To(Point3d at) => new(at, None, new ViewFrame(new ViewportTarget.Active(), Plane.WorldXY), HeldKey.LeftButton, None) {
                Face = FaceHit.Of(reference, at, doc.ModelAbsoluteTolerance),
            };

            BrushStroke drawn = new HeldBrush(0.2, units).Moved(To(new Point3d(3, 0, 1)), straight: true).Pressed().Moved(To(new Point3d(4, 1, 2)), straight: true).Finished().ThrowIfFail();

            Assert.Equal([false, true, false], drawn.Stroke.Points.Map(static point => point.Corner));
            RhinoHost.PointsClose(new Point3d(4, 0, 1.5), drawn.Stroke.Points[1].At, doc.ModelAbsoluteTolerance);
            Assert.True(drawn.Stroke.Points[1].Normal is { X: > 0d, Y: < 0d });
            Assert.Equal(reference.ObjectId, Assert.Single(drawn.On).Object.Id);
        }))));

    [Fact]
    public void AnEraserLeavesBothEndsAndTheFirstKeepsTheId() {
        SurfaceStroke stroke = Drawn(new Point3d(0, 0, 1), new Point3d(4, 0, 1));

        Seq<SurfaceStroke> left = stroke.Erased(Drawn(new Point3d(2, 0, 0), new Point3d(2, 0, 2)));

        Assert.Equal([true, false], left.Map(part => part.Id == stroke.Id));
        RhinoHost.PointsClose(new Point3d(1.9, 0, 1), left[0].Points[^1].At, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(2.1, 0, 1), left[1].Points[0].At, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public void AStrokeScaledOrMirroredWithItsWallKeepsItsShareOfTheFaceAndItsOutwardSide() {
        StrokePoint scaled = Drawn(new Point3d(1, 0, 1)).Transformed(Transform.Scale(Plane.WorldXY, 4, 9, 1)).ThrowIfFail().Points[0];
        StrokePoint mirrored = Drawn(new Point3d(1, 0, 1)).Transformed(Transform.Mirror(Plane.WorldZX)).ThrowIfFail().Points[0];

        Assert.Equal(0.4, scaled.Width, RhinoMath.SqrtEpsilon);
        Assert.Equal(0.2, mirrored.Width, RhinoMath.SqrtEpsilon);
        Assert.True(scaled.Normal.EpsilonEquals(-Vector3d.YAxis, RhinoMath.SqrtEpsilon));
        Assert.True(mirrored.Normal.EpsilonEquals(Vector3d.YAxis, RhinoMath.SqrtEpsilon));
    }
}
