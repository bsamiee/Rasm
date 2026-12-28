using CsCheck;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TrackTests {
    private static readonly double s_close = ModelGrid.Model.Absolute;

    // --- [SHAPES]

    [Fact]
    public void RetiringOneDrawnGripKeepsTheSourceAndTheNextGripUsable() {
        using LineCurve shape = new(Point3d.Origin, new Point3d(4d, 0d, 0d));
        Handle handle = new(new WidgetPart(new Primitive.Path(ScalarPoint.Origin)));
        GeometryBase Drawn() => Assert.IsType<Primitive.Geometry>(Assert.Single(handle.Drawn(shape).Grip.Primitives)).Value;
        Drawn().Dispose();
        using GeometryBase next = Drawn();

        RhinoHost.PointsClose(new Point3d(-2d, 0d, 0d), next.GetBoundingBox(accurate: true).Min, s_close);
        RhinoHost.PointsClose(Point3d.Origin, shape.PointAtStart, s_close);
    }

    // --- [STATIONS]

    [Fact]
    public void ThroughStationsMapEachValueToItsOwnPointInBothDirections()
        => ModelGrid.Frame.Select(ModelGrid.Size, Gen.Bool).Sample(static (frame, size, descending) => {
            Seq<(double At, Point3d Point)> stations = Seq(0d, 1d, 7d, 8d)
                .Map((at, index) => (At: descending ? -at : at, Point: frame.PointAt(size * index, size * index * index))).Strict();
            Track track = Assert.Single(Track.Through(stations).ToSeq());

            Assert.All(stations, station => RhinoHost.PointsClose(station.Point, track.At(station.At).ThrowIfFail().Origin, s_close));
            Assert.All(stations, station => Assert.Equal(station.At,
                track.Moved(ScalarScope.Still, stations[0].At, stations[0].Point, station.Point, snapped: true).ThrowIfFail(), s_close));
        });

    [Fact]
    public void ThroughRefusesStationsThatRepeatAPointOrTurnBack() {
        Point3d next = new(1d, 0d, 0d);

        Assert.True(Track.Through(Seq((0d, Point3d.Origin), (1d, Point3d.Origin), (2d, next))).IsNone);
        Assert.True(Track.Through(Seq((0d, Point3d.Origin), (2d, next), (1d, new Point3d(2d, 0d, 0d)))).IsNone);
    }

    // --- [GRID_LATTICE]

    [Fact]
    public void GridSnapStepsAlongAnAxisOfTheConstructionPlaneOrTheWorldAndNoOtherWay() {
        Plane turned = new(new Point3d(3d, 4d, 0d), new Vector3d(4d, 3d, 0d), new Vector3d(-3d, 4d, 0d));

        Line along = Assert.Single(Lattice(-3d * turned.YAxis).ToSeq());
        RhinoHost.PointsClose(turned.Origin, along.From, s_close);
        RhinoHost.PointsClose(new Point3d(3.3d, 3.6d, 0d), along.To, s_close);
        RhinoHost.PointsClose(new Point3d(0.5d, 0d, 0d), Assert.Single(Lattice(Vector3d.XAxis).ToSeq()).To, s_close);
        Assert.True(Lattice(new Vector3d(1d, 1d, 0d)).IsNone);
        Assert.True(Lattice(turned.YAxis, snapping: false).IsNone);

        Option<Line> Lattice(Vector3d direction, bool snapping = true) {
            ModelAidSettingsState aids = ModelAidSettings.GetDefaultState();
            aids.GridSnap = snapping;
            return new DraftingAids(aids, new ConstructionPlane { Plane = turned, SnapSpacing = 0.5d }, SmartTrackSettings.GetDefaultState()).Lattice(direction);
        }
    }
}
