using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveFormTests {

    // --- [TRACES]

    [Fact]
    public Task AClockwiseArcAndItsCounterclockwiseNeighborMeetAtTheScaledJointInTheLocalFrame()
        => ModelGrid.Frame.Select(Gen.Int[2, 9]).SampleAsync(static async (frame, scale) => {
            ArcChain chain = ArcChain.Validated([
                new CircularArc(new(1, 2), new(1, 5), -double.Pi / 2d),
                new CircularArc(new(7, 2), new(4, 2), double.Pi / 2d),
            ], ModelGrid.Model.Absolute).ThrowIfFail();
            using Curve path = await RhinoHost.RunAsync(new CurveForm.Arcs(chain) { Scale = scale }
                .Run(ModelGrid.Model, frame).Bind(static shapes => shapes.Only));
            RhinoHost.PointsClose(frame.PointAt(scale, 5 * scale), path.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(4 * scale, 2 * scale), path.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(7 * scale, -scale), path.PointAtEnd, ModelGrid.Model.Absolute);
            Assert.Equal(3d * double.Pi * scale, path.GetLength(), ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public Task EllipticTrimsPreserveTheSemiaxesAndAnglesInThePlacedFrame()
        => ModelGrid.Frame.Select(Gen.Int[5, 11], Gen.Int[1, 4], Gen.Int[1, 8], Gen.Int[2, 8])
            .SampleAsync(static async (frame, major, minor, start, sweep) => {
                double from = start * double.Pi / 8d;
                double to = from + sweep * double.Pi / 8d;
                CurveForm.Elliptic trim = new(major, minor) { Angles = Some(new Interval(from, to)) };
                using Curve arc = await RhinoHost.RunAsync(trim.Run(ModelGrid.Model, frame).Bind(static pieces => pieces.Only));
                RhinoHost.PointsClose(frame.PointAt(major * double.Cos(from), minor * double.Sin(from)), arc.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(frame.PointAt(major * double.Cos(to), minor * double.Sin(to)), arc.PointAtEnd, ModelGrid.Model.Absolute);
                Vector3d middle = arc.PointAtNormalizedLength(0.5d) - frame.Origin;
                double x = middle * frame.XAxis / major;
                double y = middle * frame.YAxis / minor;
                Assert.Equal(1d, x * x + y * y, RhinoMath.SqrtEpsilon);
            }, iter: 24);

    [Fact]
    public Task OneHarmonicTracesOneEllipseRegardlessOfItsFrequency()
        => Gen.Int[2, 8].Select(Gen.Int[5, 12], Gen.Int[2, 4], ModelGrid.Frame).SampleAsync(static async (frequency, major, minor, frame) => {
            AnalyticCurve.Harmonic wave = AnalyticCurve.Harmonic.Validated([(frequency, new(major, 0, 0), new(0, minor, 0))]).ThrowIfFail();
            using Curve path = await RhinoHost.RunAsync(new CurveForm.Analytic(wave).Run(ModelGrid.Model, frame).Bind(static shapes => shapes.Only));
            Assert.True(path.IsClosed);
            using NurbsCurve ellipse = new Ellipse(frame, major, minor).ToNurbsCurve() ?? throw NotNullException.ForNullValue();
            Assert.NotNull(ellipse);
            Assert.Equal(ellipse.GetLength(), path.GetLength(), double.Tau * ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public async Task ANonfiniteSecondSpanInvalidatesTheEntireTrace() {
        CurveForm.Function trace = new(static t => new Point3d(t, t <= 2d ? t * t : double.NaN, 0d), new Interval(-1d, 5d)) { Breaks = [2d] };
        _ = await Expect.FailReasonAsync(trace.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.Invalid);
    }

    // --- [BREAKS]

    [Theory]
    [MemberData(nameof(InvalidBreaks))]
    public async Task FunctionBreaksMustIncreaseStrictlyInsideTheDomain(double first, double second, int index) {
        CurveForm.Function graph = new(static t => new Point3d(t, t * t, 0), new Interval(0, 5)) { Breaks = [first, second] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(graph.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
        Assert.Equal(Some(index), fault.Index);
    }

    public static TheoryData<double, double, int> InvalidBreaks
        => new() {
        { 0d, 3d, 0 },
        { -1d, 3d, 0 },
        { 2d, 2d, 1 },
        { 2d, 1d, 1 },
        { 2d, 5d, 1 },
        { 2d, double.NaN, 1 },
    };
}
