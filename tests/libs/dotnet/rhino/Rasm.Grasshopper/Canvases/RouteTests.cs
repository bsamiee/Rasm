using CsCheck;
using Eto.Drawing;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class RouteTests {
    public static TheoryData<float, float, double> ForwardRuns
        => new() {
            { 20, 2, Math.Sqrt(404) },
            { 20, -3, 23 },
            { 100, -4, Math.Sqrt(10016) },
            { 100, 5, 105 },
        };

    [Theory]
    [MemberData(nameof(ForwardRuns))]
    public void AForwardRunTurnsAtTheLargerOfTheRiseAndSlopeThresholds(float width, float rise, double length) {
        Polyline path = WireRoute.Orthogonal(slope: 0.05f).Path(new PointF(-33, 51), new PointF(width - 33, rise + 51));
        Assert.Equal(length, path.Length, precision: 8);
        Point3d middle = new(width / 2 - 33, 51 + rise / 2, 0);
        Assert.Equal(0d, path.ClosestPoint(middle).DistanceTo(middle), precision: 6);
    }

    [Fact]
    public void ABackwardWireClearsBothEndsAndTurnsOnlyAtRightAngles()
        => Gen.Int[1, 200].Select(Gen.Int[1, 200], Gen.Int[-300, 300]).Sample(static (width, stub, rise) => {
            Polyline path = WireRoute.Orthogonal(stub).Path(new PointF(width, 0), new PointF(0, rise));
            Assert.Equal(new Point3d(width, 0, 0), path.First);
            Assert.Equal(new Point3d(0, rise, 0), path.Last);
            Assert.True(path.BoundingBox.Max.X >= width + stub);
            Assert.True(path.BoundingBox.Min.X <= -stub);
            Line[] segments = Assert.IsType<Line[]>(path.GetSegments());
            Assert.All(segments, static line => Assert.True(line.FromX == line.ToX != (line.FromY == line.ToY)));
            Assert.All(segments.Zip(segments.Skip(1)), static corner =>
                Assert.Equal(0d, corner.First.Direction * corner.Second.Direction));
        });

    [Fact]
    public Task AnOversizedFilletPreservesBothEndsAndUsesTheShorterLegAsItsRadius()
        => RhinoHost.RunAsync((
            from installed in new WireRoute(static (a, b) => [new(a.X, a.Y, 0), new(b.X, a.Y, 0), new(b.X, b.Y, 0)]) { Radius = 100 }.Install
            from observed in IO.lift(static () => {
                WireShape wire = WireShape.Create(PointF.Empty, new PointF(10, 2));
                Assert.Equal(0f, wire.DistanceTo(PointF.Empty));
                Assert.Equal(0f, wire.DistanceTo(new PointF(10, 2)));
                Assert.Equal(2f * (MathF.Sqrt(2f) - 1f), wire.DistanceTo(new PointF(10, 0)), tolerance: 0.1f);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task ACompetingRouteCannotReplaceAnInvisibleWireOrLeaveItInstalled()
        => RhinoHost.RunAsync((
            from refused in (
                from installed in (WireRoute.Straight with { Opacity = static (_, _) => 0f }).Install
                from failed in WireRoute.Orthogonal().Install.Bracket().Try().Run().As()
                from observed in IO.lift(static () => {
                    WireShape wire = WireShape.Create(PointF.Empty, new PointF(100, 100));
                    Assert.Equal(float.PositiveInfinity, wire.DistanceTo(new PointF(50, 50)));
                    Assert.False(wire.Intersects(new RectangleF(45, 45, 10, 10)));
                })
                select failed).Bracket()
            from restored in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Taken);
                Assert.Null(WireShape.ShapeType);
            })
            select unit).OnMainThread);
}
