using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveCrossingTests {
    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(Rhino.RhinoMath.UnsetValue)]
    public void AnInvalidLocationCannotChooseAnIntersection(double x) {
        Point3d first = new(1d, 2d, 0d);
        Point3d second = new(4d, 2d, 0d);
        CurveEvents crossings = new([new CurveEvent.Touch(first, first, 1d, None), new CurveEvent.Touch(second, second, 4d, None)]);
        _ = Expect.FailedReason(crossings.Nearest(new Point3d(x, 2d, 0d)), RhinoReason.Invalid);
    }

    [Fact]
    public Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            Assert.NotNull(box);
            using LineCurve through = new(new Point3d(-x, y / 3d, z / 4d), new Point3d(2d * x, y / 3d, z / 4d)) { Domain = new Interval(-7, 5) };
            CurveEvents crossed = await RhinoHost.RunAsync(new CurveCrossing.WithBrep(box).Run(ModelGrid.Model, through));
            Seq<(double Parameter, Point3d Point)> hits = crossed.Events
                .Choose(static found => found is CurveEvent.Touch touch ? Some((touch.Parameter, Point: touch.OnCurve)) : None).Strict();
            Assert.Equal(crossed.Events.Count, hits.Count);
            Assert.Collection(hits.OrderBy(static hit => hit.Parameter),
                entry => {
                    Assert.Equal(-3d, entry.Parameter, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(0, y / 3d, z / 4d), entry.Point, ModelGrid.Model.Absolute);
                },
                exit => {
                    Assert.Equal(1d, exit.Parameter, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(x, y / 3d, z / 4d), exit.Point, ModelGrid.Model.Absolute);
                });
        });

    [Fact]
    public async Task AnOverlapKeepsBothParameterDomainsAndRemainsSelectableInsideTheSpan() {
        using LineCurve first = new(new Line(Point3d.Origin, new Point3d(10, 0, 0)), 7d, 27d);
        using LineCurve second = new(new Line(new Point3d(2, 0, 0), new Point3d(8, 0, 0)), -9d, -3d);
        CurveEvents events = await RhinoHost.RunAsync(new CurveCrossing.WithCurve(second).Run(ModelGrid.Model, first));
        Point3d query = new(5, 1, 0);
        _ = Expect.FailedReason(events.Nearest(query, Some(new Interval(7, 10))), RhinoReason.Missing);
        CurveEvent.Overlap span = Assert.IsType<CurveEvent.Overlap>(events.Nearest(query, Some(new Interval(16, 18))).ThrowIfFail());
        CurveEventOther.OnCurve other = Assert.IsType<CurveEventOther.OnCurve>(Assert.Single(span.Other.ToSeq()));
        Assert.Equal(11d, span.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(23d, span.Domain.T1, ModelGrid.Model.Absolute);
        Assert.Equal(-9d, other.Domain.T0, ModelGrid.Model.Absolute);
        Assert.Equal(-3d, other.Domain.T1, ModelGrid.Model.Absolute);
    }
}
