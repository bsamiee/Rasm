using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveDivisionTests {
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
}
