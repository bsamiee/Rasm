using CsCheck;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RailTests {
    private static readonly double s_close = ModelGrid.Model.Absolute;

    [Fact]
    public void EqualCirclesShareOneRailAcrossRedraws()
        => ModelGrid.Frame.Select(ModelGrid.Size).Sample(static (frame, radius) => {
            Rail first = Rail.Around(new Circle(frame, radius));

            Assert.Same(first, Rail.Around(new Circle(frame, radius)));
            Assert.NotSame(first, Rail.Around(new Circle(frame, 2d * radius)));
        });

    [Fact]
    public void ThroughStationsMapEachValueToItsOwnPointInBothDirections()
        => ModelGrid.Frame.Select(ModelGrid.Size, Gen.Bool).Sample(static (frame, size, descending) => {
            Seq<(double At, Point3d Point)> stations = Seq(0d, 1d, 7d, 8d)
                .Map((at, index) => (At: descending ? -at : at, Point: frame.PointAt(size * index, size * index * index))).Strict();
            Rail rail = Assert.Single(Rail.Through(stations).ToSeq());

            Assert.Same(rail, Assert.Single(Rail.Through(stations).ToSeq()));
            Assert.All(stations, station => RhinoHost.PointsClose(station.Point, rail.At(ScalarScope.Still, station.At).ThrowIfFail().Origin, s_close));
            Assert.All(stations, station => Assert.Equal(station.At,
                rail.Moved(ScalarScope.Still, stations[0].At, stations[0].Point, station.Point, snapped: true).ThrowIfFail(), s_close));
        });

    [Fact]
    public void ThroughRefusesStationsThatRepeatAPointOrTurnBack()
        => ModelGrid.Point.Select(ModelGrid.Offset).Where(static pair => pair.Item2.Length > s_close).Sample(static (start, step) => {
            Assert.True(Rail.Through(Seq((0d, start), (1d, start), (2d, start + step))).IsNone);
            Assert.True(Rail.Through(Seq((0d, start), (2d, start + step), (1d, start + 2d * step))).IsNone);
        });

    [Fact]
    public void APathRailEvaluatesOneSharedCurvePerPointSet()
        => ModelGrid.Point.Select(ModelGrid.Offset, ModelGrid.Offset).Sample(static (start, first, second) => {
            Primitive.Path path = new(start, start + first, start + first + second);
            Curve shaped = new Rail(path, 0d, 1d).Shaped(ScalarScope.Still).ThrowIfFail();

            Assert.Same(shaped, new Rail(path, 0d, 1d).Shaped(ScalarScope.Still).ThrowIfFail());
            Assert.Same(shaped, new Rail(new Primitive.Path(start, start + first, start + first + second), -1d, 2d).Shaped(ScalarScope.Still).ThrowIfFail());
            GC.KeepAlive(shaped);
        });

    [Fact]
    public void ADrawnGripKeepsOneGeometryAcrossRedraws() {
        using LineCurve shape = new(Point3d.Origin, new Point3d(4d, 0d, 0d));
        Handle handle = new(new WidgetPart(new Primitive.Path(ScalarPoint.Origin)));
        GeometryBase Drawn() => Assert.IsType<Primitive.Geometry>(Assert.Single(handle.Drawn(shape).Grip.Primitives)).Value;
        GeometryBase first = Drawn();

        Assert.Same(first, Drawn());
        RhinoHost.PointsClose(new Point3d(-2d, 0d, 0d), first.GetBoundingBox(accurate: true).Min, s_close);
    }

    [Fact]
    public void TheGridLatticeFollowsTheConstructionPlaneOnlyWhileGridSnapIsOn()
        => ModelGrid.Frame.Select(ModelGrid.Size, Gen.Bool).Sample(static (frame, spacing, snapping) => {
            Option<Line> along = Drafting(frame, spacing, snapping).Lattice(-3d * frame.YAxis);

            Assert.Equal(snapping, along.IsSome);
            along.Iter(line => {
                RhinoHost.PointsClose(frame.Origin, line.From, s_close);
                RhinoHost.PointsClose(frame.Origin - spacing * frame.YAxis, line.To, s_close);
            });
        });

    [Fact]
    public void TheGridLatticeRefusesADirectionAlongNoGridAxis()
        => ModelGrid.Size.Sample(static spacing => {
            Plane turned = Plane.WorldXY;
            Assert.True(turned.Rotate(double.Pi / 6d, Vector3d.ZAxis));

            Assert.True(Drafting(turned, spacing, snapping: true).Lattice(new Vector3d(1d, 1d, 0d)).IsNone);
            Assert.True(Drafting(turned, spacing, snapping: true).Lattice(Vector3d.XAxis).IsSome);
        });

    private static DraftingAids Drafting(Plane frame, double spacing, bool snapping) {
        ModelAidSettingsState aids = ModelAidSettings.GetDefaultState();
        aids.GridSnap = snapping;
        return new DraftingAids(aids, new ConstructionPlane { Plane = frame, SnapSpacing = spacing }, SmartTrackSettings.GetDefaultState());
    }
}
