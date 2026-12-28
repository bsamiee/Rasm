using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveFormTests {
    [Fact]
    public Task AClockwiseArcAndItsCounterclockwiseNeighborMeetAtTheScaledJointInTheLocalFrame()
        => ModelGrid.Frame.Select(Gen.Int[2, 9]).SampleAsync(static async (frame, scale) => {
            ArcChain chain = ArcChain.Validated([
                new CircularArc(new(1, 2), new(1, 5), -double.Pi / 2d),
                new CircularArc(new(7, 2), new(4, 2), double.Pi / 2d),
            ], ModelGrid.Model.Absolute).ThrowIfFail();
            using Curve path = await RhinoHost.RunAsync(new CurveForm.Placed(chain) { Scale = scale }
                .Run(ModelGrid.Model, frame));
            RhinoHost.PointsClose(frame.PointAt(scale, 5 * scale), path.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(4 * scale, 2 * scale), path.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(7 * scale, -scale), path.PointAtEnd, ModelGrid.Model.Absolute);
            Assert.Equal(3d * double.Pi * scale, path.GetLength(), ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public async Task AStraightPieceOfAChainIsDrawnAsALineAndReadBackWithTheChain() {
        ArcChain chain = ArcChain.About(new(-1, 0), [new ArcTurn.To(new(0, 0), new(0, 1)), new ArcTurn.To(new(1.5, 1d - 1e6), new(3, 1))], ModelGrid.Model.Absolute).ThrowIfFail();
        using Curve path = await RhinoHost.RunAsync(new CurveForm.Placed(chain) { Scale = 4d }.Run(ModelGrid.Model, Plane.WorldXY));
        _ = Assert.IsType<LineCurve>(Assert.IsType<PolyCurve>(path).SegmentCurve(1));
        ArcChain read = Assert.IsType<ArcChain>(CurveShape.Of(ModelGrid.Model, path).ThrowIfFail().Value);
        Assert.Equal(2, read.Arcs.Count);
        Assert.Equal(4d * chain.Length, read.Length, ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task EllipticTrimsPreserveTheSemiaxesAndAnglesInThePlacedFrame()
        => ModelGrid.Frame.Select(Gen.Int[5, 11], Gen.Int[1, 4], Gen.Int[1, 8], Gen.Int[2, 8])
            .SampleAsync(static async (frame, major, minor, start, sweep) => {
                double from = start * double.Pi / 8d;
                double to = from + sweep * double.Pi / 8d;
                CurveForm.Placed trim = new(new CurveShape.EllipticArc(new Ellipse(Plane.WorldXY, major, minor), new Interval(from, to)));
                using Curve arc = await RhinoHost.RunAsync(trim.Run(ModelGrid.Model, frame));
                RhinoHost.PointsClose(frame.PointAt(major * double.Cos(from), minor * double.Sin(from)), arc.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(frame.PointAt(major * double.Cos(to), minor * double.Sin(to)), arc.PointAtEnd, ModelGrid.Model.Absolute);
                Vector3d middle = arc.PointAtNormalizedLength(0.5d) - frame.Origin;
                double x = middle * frame.XAxis / major;
                double y = middle * frame.YAxis / minor;
                Assert.Equal(1d, x * x + y * y, RhinoMath.SqrtEpsilon);
                CurveShape read = CurveShape.Of(ModelGrid.Model, arc, frame).ThrowIfFail();
                using Curve again = await RhinoHost.RunAsync(new CurveForm.Placed(read).Run(ModelGrid.Model, frame));
                _ = Assert.IsType<CurveShape.EllipticArc>(read.Value);
                RhinoHost.PointsClose(arc.PointAtStart, again.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(arc.PointAtEnd, again.PointAtEnd, ModelGrid.Model.Absolute);
                Assert.Equal(arc.GetLength(), again.GetLength(), ModelGrid.Model.Absolute);
            }, iter: 24);

    [Fact]
    public Task OneHarmonicTracesOneEllipseRegardlessOfItsFrequency()
        => Gen.Int[2, 8].Select(Gen.Int[5, 12], Gen.Int[2, 4], ModelGrid.Frame).SampleAsync(static async (frequency, major, minor, frame) => {
            ParametricCurve wave = ParametricCurve.Harmonic.Validated([(frequency, new(major, 0, 0), new(0, minor, 0))]).ThrowIfFail();
            using Curve path = await RhinoHost.RunAsync(new CurveForm.Placed(wave).Run(ModelGrid.Model, frame));
            using NurbsCurve ellipse = Assert.IsType<NurbsCurve>(new Ellipse(frame, major, minor).ToNurbsCurve());
            Assert.True(path.IsClosed);
            Assert.Equal(ellipse.GetLength(), path.GetLength(), double.Tau * ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public async Task ANonfiniteSecondSpanInvalidatesTheEntireTrace() {
        CurveForm.Function trace = new(static t => new Point3d(t, t <= 2d ? t * t : double.NaN, 0d), new Interval(-1d, 5d)) { Breaks = [2d] };
        _ = await Expect.FailReasonAsync(trace.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(0d, 3d, 0)]
    [InlineData(-1d, 3d, 0)]
    [InlineData(2d, 2d, 1)]
    [InlineData(2d, 1d, 1)]
    [InlineData(2d, 5d, 1)]
    [InlineData(2d, double.NaN, 1)]
    public async Task FunctionBreaksMustIncreaseStrictlyInsideTheDomain(double first, double second, int index) {
        CurveForm.Function graph = new(static t => new Point3d(t, t * t, 0), new Interval(0, 5)) { Breaks = [first, second] };
        Assert.Equal(Some(index), (await Expect.FailReasonAsync(graph.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange)).Index);
    }
}

public sealed class CurveShapeTests {
    [Fact]
    public async Task RecognizingAnArcPreservesItsOpenSweepWhenRebuilt() {
        using ArcCurve curve = new(new Arc(new Circle(new Point3d(4, 7, -2), 9d), Math.PI / 3d));
        CurveShape shape = CurveShape.Of(ModelGrid.Model, curve).ThrowIfFail();
        using Curve lowered = await RhinoHost.RunAsync(new CurveForm.Placed(shape).Run(ModelGrid.Model, Plane.WorldXY));
        Assert.Equal(Math.PI / 3d, Assert.IsType<Arc>(shape.Value).Angle, ModelGrid.Model.Angle);
        Assert.Equal(3d * Math.PI, lowered.GetLength(), ModelGrid.Model.Absolute);
        Assert.False(lowered.IsClosed);
        RhinoHost.PointsClose(new Point3d(13, 7, -2), lowered.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(8.5, 7 + 4.5 * Math.Sqrt(3d), -2), lowered.PointAtEnd, ModelGrid.Model.Absolute);
    }
}

public sealed class CatenaryTests {
    [Fact]
    public Task AChainSuspendedBetweenEqualHeightsReportsItsAnalyticSagAndLength()
        => Gen.Int[3, 12].Select(Gen.Int[3, 12], ModelGrid.Frame).SampleAsync(static async (halfSpan, scale, frame) => {
            double wide = (double)halfSpan / scale;
            double length = 2d * scale * double.Sinh(wide);
            Point3d apex = frame.Origin - scale * (double.Cosh(wide) - 1d) * frame.ZAxis;
            (Point3d Start, Point3d End) ends = (frame.PointAt(-halfSpan, 0d), frame.PointAt(halfSpan, 0d));
            await Assert.AllAsync<Catenary>([
                new Catenary.Parameter(-frame.ZAxis, scale), new Catenary.Length(-frame.ZAxis, length), new Catenary.Apex(-frame.ZAxis, apex), new Catenary.Through(-frame.ZAxis, apex),
            ], async chain => {
                using Shapes<Curve> result = await RhinoHost.RunAsync(chain.Run(ModelGrid.Model, ends));
                Curve curve = Assert.Single(result.Values);
                RhinoHost.PointsClose(ends.Start, curve.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(ends.End, curve.PointAtEnd, ModelGrid.Model.Absolute);
                Finding.Catenary fit = Assert.Single(result.Findings.OfType<Finding.Catenary>());
                Assert.Equal(scale, fit.Parameter, ModelGrid.Model.Absolute);
                Assert.Equal(length, fit.Length, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(apex, fit.Apex, ModelGrid.Model.Absolute);
            });
        }, iter: 12);
}
