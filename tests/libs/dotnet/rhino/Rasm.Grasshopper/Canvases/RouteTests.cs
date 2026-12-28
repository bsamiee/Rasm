using CsCheck;
using Eto.Drawing;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RouteTests {
    [Fact]
    public void AnOrthogonalWireJoinsItsSocketsAtRightAnglesAndClearsBothWhenItRunsBack()
        => Gen.Int[-200, 200].Select(Gen.Int[1, 200], Gen.Int[3, 300], Gen.OneOf(-1, 1)).Sample(static (run, stub, rise, side) => {
            Polyline path = WireRoute.Orthogonal(stub).Path(PointF.Empty, new PointF(run, side * rise));
            Assert.Equal((Point3d.Origin, new Point3d(run, side * rise, 0)), (path.First, path.Last));
            int reach = run < 0 ? stub : 0;
            Assert.True(path.BoundingBox.Max.X >= reach);
            Assert.True(path.BoundingBox.Min.X <= run - reach);
            Line[] segments = Assert.IsType<Line[]>(path.GetSegments());
            Assert.All(segments, static line => Assert.True(line.FromX == line.ToX != (line.FromY == line.ToY)));
            Assert.All(segments.Zip(segments.Skip(1)), static corner => Assert.Equal(0d, corner.First.Direction * corner.Second.Direction));
        });

    [Fact]
    public Task AnInstalledRouteShapesTheHostsWiresAndGivesWayToNoOtherUntilItsScopeEnds()
        => RhinoHost.RunAsync((
            from held in (
                from installed in new WireRoute(static (a, b) => [new(a.X, a.Y, 0), new(b.X, a.Y, 0), new(b.X, b.Y, 0)]) { Radius = 100 }.Install
                from refused in WireRoute.Straight.Install.Bracket().Try().Run().As()
                from observed in IO.lift(() => {
                    _ = Expect.FailedReason(refused, RhinoReason.Taken);
                    WireShape wire = WireShape.Create(PointF.Empty, new PointF(10, 2));
                    Assert.Equal((0f, 0f), (wire.DistanceTo(PointF.Empty), wire.DistanceTo(new PointF(10, 2))));
                    Assert.Equal(2f * (MathF.Sqrt(2f) - 1f), wire.DistanceTo(new PointF(10, 0)), tolerance: 0.1f);
                })
                select unit).Bracket()
            from released in IO.lift(static () => Assert.Null(WireShape.ShapeType))
            select unit).OnMainThread);

    [Fact]
    public void AnInvisibleWireCannotBePicked() {
        WireShape wire = (WireRoute.Straight with { Opacity = static (_, _) => 0f }).Shape(PointF.Empty, new PointF(100, 100));
        Assert.Equal(float.PositiveInfinity, wire.DistanceTo(new PointF(50, 50)));
        Assert.False(wire.Intersects(new RectangleF(45, 45, 10, 10)));
    }
}
