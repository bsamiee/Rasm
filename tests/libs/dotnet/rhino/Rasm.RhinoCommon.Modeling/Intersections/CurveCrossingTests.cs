using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveCrossingTests {
    [Fact]
    public async Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        using LineCurve through = new(new Point3d(-8, 2, 1), new Point3d(16, 2, 1)) { Domain = new Interval(-7, 5) };
        CurveEvents crossed = await RhinoHost.RunAsync(new CurveCrossing(box).Run(ModelGrid.Model, through));
        Assert.All(crossed.Events, static hit => Assert.False(hit.Overlaps));
        Assert.Collection(crossed.Events.OrderBy(static hit => hit.Domain.T0),
            static entry => {
                Assert.Equal(-3d, entry.Domain.T0, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, 2, 1), entry.OnCurve.Start, ModelGrid.Model.Absolute);
            },
            static exit => {
                Assert.Equal(1d, exit.Domain.T0, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(8, 2, 1), exit.OnCurve.Start, ModelGrid.Model.Absolute);
            });
    }

    [Fact]
    public async Task AnOverlapKeepsBothParameterDomainsAndIsNearestOnlyInsideItsSpan() {
        using LineCurve first = new(new Line(Point3d.Origin, new Point3d(10, 0, 0)), 7d, 27d);
        using LineCurve second = new(new Line(new Point3d(2, 0, 0), new Point3d(8, 0, 0)), -9d, -3d);
        CurveEvents events = await RhinoHost.RunAsync(new CurveCrossing(second).Run(ModelGrid.Model, first));
        Point3d query = new(5, 1, 0);
        _ = Expect.FailedReason(events.Nearest(first, query, Some(new Interval(7, 10))), RhinoReason.Missing);
        _ = Expect.FailedReason(events.Nearest(first, new Point3d(double.NaN, 1, 0)), RhinoReason.Invalid);
        CurveEvent span = events.Nearest(first, query, Some(new Interval(16, 18))).ThrowIfFail().Event;
        Interval other = Assert.IsType<Interval>(Assert.Single(span.Other.ToSeq()).Value);
        Assert.Equal(11d, span.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(23d, span.Domain.T1, ModelGrid.Model.Absolute);
        Assert.Equal(-9d, other.T0, ModelGrid.Model.Absolute);
        Assert.Equal(-3d, other.T1, ModelGrid.Model.Absolute);
    }
}
