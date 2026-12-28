using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceStrokeTests {
    private static readonly Guid s_id = new("6a4d3c1e-2f7b-4b58-9d0a-51c8e7f2a903");

    private static SurfaceStroke Drawn(params Seq<Point3d> places) => new(s_id, places.Map(static at => new StrokePoint(at, -Vector3d.YAxis, 0.2, 1d)).Strict());

    private static FaceHit On(RhinoDoc doc, Guid wall, Point3d at) {
        using ObjRef reference = new(doc, wall);
        return Assert.Single(FaceHit.Of(reference, at, doc.ModelAbsoluteTolerance).ToSeq());
    }

    private static PointMove Move(FaceHit hit) => new(hit.At, None, new ViewFrame(new ViewportTarget.Active(), Plane.WorldXY), HeldKey.LeftButton, None) { Face = hit };

    [Fact]
    public Task ABrushTakenAroundACornerBendsAtTheArrisByTheShortestWay()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc => DocumentUnits.Read(doc).Bind(units => IO.lift(() => {
            using Brep wall = new Box(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2), new Interval(0, 3)).ToBrep();
            Guid id = doc.Objects.AddBrep(wall);
            FaceHit front = On(doc, id, new Point3d(3, 0, 1));
            FaceHit side = On(doc, id, new Point3d(4, 1, 2));
            BrushStroke drawn = new HeldBrush(0.2, units).Moved(Move(front), straight: true).Pressed().Moved(Move(side), straight: true).Finished().ThrowIfFail();

            Assert.Equal(3, drawn.Stroke.Points.Count);
            StrokePoint arris = drawn.Stroke.Points[1];
            Assert.True(arris.Corner);
            Assert.True(arris.At.EpsilonEquals(new Point3d(4, 0, 1.5), doc.ModelAbsoluteTolerance));
            Assert.True(arris.Normal * Vector3d.XAxis > 0d && arris.Normal * -Vector3d.YAxis > 0d);
            Assert.Equal(id, Assert.Single(drawn.On).Object.Id);
        }))));

    [Fact]
    public Task AnEraserLeavesBothEndsAndTheFirstKeepsTheId()
        => RhinoHost.RunAsync(RhinoHost.Headless(static _ => IO.lift(static () => {
            Seq<SurfaceStroke> left = Drawn(new Point3d(0, 0, 1), new Point3d(4, 0, 1)).Erased(Drawn(new Point3d(2, 0, 0), new Point3d(2, 0, 2)));

            Assert.Equal(2, left.Count);
            Assert.Equal(s_id, left[0].Id);
            Assert.NotEqual(s_id, left[1].Id);
            Assert.Equal((0d, 1.9), (left[0].Points[0].At.X, left[0].Points[^1].At.X), (first, second) =>
                double.Abs(first.Item1 - second.Item1) + double.Abs(first.Item2 - second.Item2) < RhinoMath.SqrtEpsilon);
            Assert.Equal(2.1, left[1].Points[0].At.X, 6);
        })));

    [Fact]
    public Task AStrokeScaledWithItsWallKeepsItsShareOfTheFaceAndItsOutwardSide()
        => RhinoHost.RunAsync(RhinoHost.Headless(static _ => IO.lift(static () => {
            StrokePoint scaled = Drawn(new Point3d(1, 0, 1)).Transformed(Transform.Scale(Plane.WorldXY, 4, 9, 1)).ThrowIfFail().Points[0];
            StrokePoint mirrored = Drawn(new Point3d(1, 0, 1)).Transformed(Transform.Mirror(Plane.WorldZX)).ThrowIfFail().Points[0];

            Assert.Equal(0.4, scaled.Width, 9);
            Assert.True(scaled.Normal.EpsilonEquals(-Vector3d.YAxis, RhinoMath.SqrtEpsilon));
            Assert.Equal(0.2, mirrored.Width, 9);
            Assert.True(mirrored.Normal.EpsilonEquals(Vector3d.YAxis, RhinoMath.SqrtEpsilon));
        })));
}
