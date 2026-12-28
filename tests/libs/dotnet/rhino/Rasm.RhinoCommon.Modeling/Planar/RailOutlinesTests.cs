using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Planar;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Planar;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RailOutlinesTests {
    [Fact]
    public Task AdjacentRailOutlinesKeepTheSharedCutAndEncloseTheirOwnAnnularSectors()
        => Gen.Int[3, 20].Select(Gen.Int[1, 8], ModelGrid.Fraction).SampleAsync(static async (radius, width, fraction) => {
            double outside = radius + width;
            Circle insideRail = new(Plane.WorldXY, radius);
            Circle outsideRail = new(Plane.WorldXY, outside);
            using ArcCurve inner = new(insideRail);
            using ArcCurve outer = new(outsideRail);
            double joint = 0.75d + fraction;
            Line start = new(insideRail.PointAt(0.25d), outsideRail.PointAt(0.25d));
            Line middle = new(insideRail.PointAt(joint), outsideRail.PointAt(joint));
            Line end = new(insideRail.PointAt(2.5d), outsideRail.PointAt(2.5d));
            using Shapes<Curve> stones = await RhinoHost.RunAsync(new RailOutlines(Seq(end, start, middle)).Run(ModelGrid.Model, (inner, outer)));
            Assert.Equal(2, stones.Values.Count);
            Assert.All(stones.Values, (stone, index) => {
                Assert.True(stone.IsClosed);
                Assert.True(stone.ClosestPoint(middle.PointAt(0.5d), out double at));
                RhinoHost.PointsClose(middle.PointAt(0.5d), stone.PointAt(at), ModelGrid.Model.Absolute);
                double sweep = index is 0 ? joint - 0.25d : 2.5d - joint;
                using AreaMassProperties? mass = AreaMassProperties.Compute(stone);
                Assert.NotNull(mass);
                Assert.Equal(0.5d * (outside * outside - (double)radius * radius) * sweep, mass.Area, ModelGrid.Model.Absolute);
            });
            Assert.Equal(Seq(Seq(1, 2), Seq(2, 0)), stones.Sources);
        }, iter: 12);

    [Fact]
    public async Task AMissedOuterRailIdentifiesTheCutThatWouldLeaveTheLastOutlineOpen() {
        using LineCurve inner = new(Point3d.Origin, new Point3d(10d, 0d, 0d));
        using LineCurve outer = new(new Point3d(0d, 3d, 0d), new Point3d(8d, 3d, 0d));
        Line first = new(new Point3d(1d, 0d, 0d), new Point3d(1d, 3d, 0d));
        Line middle = new(new Point3d(4d, 0d, 0d), new Point3d(4d, 3d, 0d));
        Line last = new(new Point3d(9d, 0d, 0d), new Point3d(9d, 3d, 0d));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new RailOutlines(Seq(first, middle, last)).Run(ModelGrid.Model, (inner, outer)), RhinoReason.Missing);
        Assert.Equal(last, Assert.IsType<Line>(fault.Subject));
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ExplicitSpansCanSkipAndReverseCutsWithoutRenumberingThem() {
        using LineCurve inner = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve outer = new(new Point3d(10, 3, 0), new Point3d(0, 3, 0));
        Seq<Line> cuts = Seq(1d, 3d, 6d, 9d).Map(static x => new Line(new Point3d(x, 0, 0), new Point3d(x, 3, 0)));
        RailOutlines outlines = new(cuts) { Spans = Some(Seq((3, 2), (0, 1))) };
        using Shapes<Curve> pieces = await RhinoHost.RunAsync(outlines.Run(ModelGrid.Model, (inner, outer)));
        Assert.Equal(Seq(Seq(3, 2), Seq(0, 1)), pieces.Sources);
        Assert.Equal(2, pieces.Values.Count);
        Assert.All(pieces.Values, static (piece, index) => {
            using AreaMassProperties? region = AreaMassProperties.Compute(piece);
            Assert.NotNull(region);
            Assert.Equal(index is 0 ? 9d : 6d, region.Area, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(index is 0 ? 7.5d : 2d, 1.5d, 0), region.Centroid, ModelGrid.Model.Absolute);
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnExplicitSpanOnClosedRailsRunsFromItsFirstCutAcrossTheSeamToItsSecond(bool opposite) {
        Circle insideRail = new(Plane.WorldXY, 4d);
        Circle outsideRail = new(Plane.WorldXY, 7d);
        Circle between = new(Plane.WorldXY, 5.5d);
        using ArcCurve inner = new(insideRail);
        using ArcCurve outer = new(opposite ? new Circle(new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.XAxis), outsideRail.Radius) : outsideRail);
        Seq<Line> cuts = Seq(1d, 3d, 5d).Map(angle => new Line(insideRail.PointAt(angle), outsideRail.PointAt(angle)));
        RailOutlines outlines = new(cuts) { Spans = Some(Seq((0, 1), (2, 0))) };
        using Shapes<Curve> pieces = await RhinoHost.RunAsync(outlines.Run(ModelGrid.Model, (inner, outer)));
        Assert.Equal(Seq(Seq(0, 1), Seq(2, 0)), pieces.Sources);
        Assert.Equal(2, pieces.Values.Count);
        Assert.All(pieces.Values, (piece, index) => {
            double sweep = index is 0 ? 2d : double.Tau - 4d;
            using AreaMassProperties? region = AreaMassProperties.Compute(piece);
            Assert.NotNull(region);
            Assert.Equal(0.5d * (49d - 16d) * sweep, region.Area, ModelGrid.Model.Absolute);
            Assert.Equal(PointContainment.Inside, piece.Contains(between.PointAt(index is 0 ? 2d : 0d), Plane.WorldXY, ModelGrid.Model.Absolute));
        });
    }
}
