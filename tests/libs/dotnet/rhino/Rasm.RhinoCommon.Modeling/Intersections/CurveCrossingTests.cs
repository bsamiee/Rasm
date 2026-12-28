using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveCrossingTests {
    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(Rhino.RhinoMath.UnsetValue)]
    public void AnInvalidLocationCannotChooseAnIntersection(double x) {
        Point3d first = new(1d, 2d, 0d);
        Point3d second = new(4d, 2d, 0d);
        CurveEvents crossings = new([new CurveEvent(1d, first, first, None), new CurveEvent(4d, second, second, None)]);
        using LineCurve line = new(new Line(new Point3d(0d, 2d, 0d), new Point3d(5d, 2d, 0d)), 0d, 5d);
        _ = Expect.FailedReason(crossings.Nearest(line, new Point3d(x, 2d, 0d)), RhinoReason.Invalid);
    }

    [Fact]
    public Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            Assert.NotNull(box);
            using LineCurve through = new(new Point3d(-x, y / 3d, z / 4d), new Point3d(2d * x, y / 3d, z / 4d)) { Domain = new Interval(-7, 5) };
            CurveEvents crossed = await RhinoHost.RunAsync(new CurveCrossing(box).Run(ModelGrid.Model, through));
            Assert.All(crossed.Events, static hit => Assert.False(hit.Overlaps));
            Assert.Collection(crossed.Events.OrderBy(static hit => hit.Domain.T0),
                entry => {
                    Assert.Equal(-3d, entry.Domain.T0, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(0, y / 3d, z / 4d), entry.OnCurve.Start, ModelGrid.Model.Absolute);
                },
                exit => {
                    Assert.Equal(1d, exit.Domain.T0, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(x, y / 3d, z / 4d), exit.OnCurve.Start, ModelGrid.Model.Absolute);
                });
        });

    [Fact]
    public async Task AnOverlapKeepsBothParameterDomainsAndRemainsSelectableInsideTheSpan() {
        using LineCurve first = new(new Line(Point3d.Origin, new Point3d(10, 0, 0)), 7d, 27d);
        using LineCurve second = new(new Line(new Point3d(2, 0, 0), new Point3d(8, 0, 0)), -9d, -3d);
        CurveEvents events = await RhinoHost.RunAsync(new CurveCrossing(second).Run(ModelGrid.Model, first));
        Point3d query = new(5, 1, 0);
        _ = Expect.FailedReason(events.Nearest(first, query, Some(new Interval(7, 10))), RhinoReason.Missing);
        CurveEvent span = events.Nearest(first, query, Some(new Interval(16, 18))).ThrowIfFail().Event;
        Assert.True(span.Overlaps);
        Interval other = Assert.IsType<Interval>(Assert.Single(span.Other.ToSeq()).Value);
        Assert.Equal(11d, span.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(23d, span.Domain.T1, ModelGrid.Model.Absolute);
        Assert.Equal(-9d, other.T0, ModelGrid.Model.Absolute);
        Assert.Equal(-3d, other.T1, ModelGrid.Model.Absolute);
    }
}
