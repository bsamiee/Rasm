using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveCombinationTests {
    [Fact]
    public async Task OverlappingAndRepeatedCuttersSplitOnceAtEachDistinctContact() {
        using LineCurve line = new(Point3d.Origin, new Point3d(13, 0, 0)) { Domain = new Interval(7, 33) };
        using LineCurve overlap = new(new Point3d(8, 0, 0), new Point3d(3, 0, 0));
        using LineCurve crossing = new(new Point3d(11, -1, 0), new Point3d(11, 1, 0));
        using Shapes<Curve> split = await RhinoHost.RunAsync(new CurveDivision.ByCurves([crossing, overlap, crossing]).Run(ModelGrid.Model, line));
        double[] cuts = [0, 3, 8, 11, 13];
        Assert.Equal(cuts.Length - 1, split.Values.Count);
        Assert.All(split.Values, (piece, at) => {
            RhinoHost.PointsClose(new Point3d(cuts[at], 0, 0), piece.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(cuts[at + 1], 0, 0), piece.PointAtEnd, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AJoinedChainKeepsTheOriginalIndicesAfterReversingTheMiddleSegment() {
        using LineCurve middle = new(new Point3d(7, 0, 0), new Point3d(3, 0, 0));
        using LineCurve last = new(new Point3d(7, 0, 0), new Point3d(7, 6, 0));
        using LineCurve separate = new(new Point3d(30, 0, 0), new Point3d(30, 2, 0));
        using LineCurve first = new(Point3d.Origin, new Point3d(3, 0, 0));
        using Shapes<Curve> joined = await RhinoHost.RunAsync(new CurveCombination.Joined().Run(ModelGrid.Model, [middle, separate, last, first]));
        Assert.Equal(2, joined.Values.Count);
        Assert.Equal(2, joined.Sources.Count);
        int chain = Assert.Single(Enumerable.Range(0, 2), index => joined.Values[index].GetLength() > 2.5d);
        Assert.Equal(13d, joined.Values[chain].GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal([0, 2, 3], joined.Sources[chain].Order());
        Assert.Equal(Seq(1), joined.Sources[1 - chain]);
        Assert.Equal(new Point3d(7, 0, 0), middle.PointAtStart);
    }

    [Fact]
    public async Task TweeningAntiparallelLinesMatchesTheirDirectionsFirst() {
        using LineCurve lower = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve upper = new(new Point3d(10, 2, 0), new Point3d(0, 2, 0));
        using Shapes<Curve> tweens = await RhinoHost.RunAsync(new CurveCombination.Tween(1).Run(ModelGrid.Model, [lower, upper]));
        Curve middle = Assert.Single(tweens.Values);
        Assert.Equal(10d, middle.GetLength(), ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(5, 1, 0), middle.PointAt(middle.Domain.Mid), ModelGrid.Model.Absolute);
    }
}
