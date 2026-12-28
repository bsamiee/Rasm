using CsCheck;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveEditTests {
    [Fact]
    public async Task RefitCannotClipAnOutOfDomainRequestToTheAvailablePartOfTheCurve() {
        using NurbsCurveFitParameters parameters = new();
        using ArcCurve arc = new(new Arc(Plane.WorldXY, 8d, double.Pi));
        CurveEdit.Refit fit = new(parameters) { Domain = Some(new Interval(arc.Domain.Mid, arc.Domain.T1 + 1d)) };
        _ = await Expect.FailReasonAsync(fit.Run(ModelGrid.Model, arc), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(8, double.Pi / 2d, -0.01)]
    [InlineData(12, double.Pi, 0.01)]
    public async Task ACloudHasTheLengthOfItsArcsAtEitherAngleLimitAndIsRefusedBeyondIt(int count, double angle, double beyond) {
        using ArcCurve circle = new(new Circle(Plane.WorldXY, 5d));
        CurveEdit.RevisionCloud revision = new(angle) { Arcs = Some(count) };
        using Curve cloud = await RhinoHost.RunAsync(revision.Run<Curve>(ModelGrid.Model, circle));
        double radius = 5d * double.Sin(double.Pi / count) / double.Sin(angle / 2d);
        Assert.True(cloud.IsClosed);
        Assert.Equal(count * radius * angle, cloud.GetLength(), ModelGrid.Model.Absolute);
        _ = await Expect.FailReasonAsync((revision with { Angle = angle + beyond }).Run(ModelGrid.Model, circle), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task ClosedRectangleChamfersAllFourCornersIncludingItsOriginalSeam() {
        using PolylineCurve rectangle = new([Point3d.Origin, new(8, 0, 0), new(8, 5, 0), new(0, 5, 0), Point3d.Origin]);
        using Curve chamfered = await RhinoHost.RunAsync(new CurveEdit.ChamferCorners(1d, 2d).Run<Curve>(ModelGrid.Model, rectangle));
        Assert.True(chamfered.IsValidWithLog(out string log), log);
        Assert.True(chamfered.IsClosed);
        Assert.Equal(26d - 4d * (3d - Math.Sqrt(5d)), chamfered.GetLength(), ModelGrid.Model.Absolute);
        Assert.True(chamfered.ClosestPoint(Point3d.Origin, out double nearest));
        Assert.Equal(2d / Math.Sqrt(5d), chamfered.PointAt(nearest).DistanceTo(Point3d.Origin), ModelGrid.Model.Absolute);
        Assert.Equal(26d, rectangle.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task SeparatedChamfersKeepTheRemainingHalfUnitBetweenCorners() {
        using PolylineCurve path = new([Point3d.Origin, new(4, 0, 0), new(4, 2.5, 0), new(8, 2.5, 0)]);
        using Curve cut = await RhinoHost.RunAsync(new CurveEdit.ChamferCorners(1d, 1d).Run<Curve>(ModelGrid.Model, path));
        Assert.Equal(6.5d + 2d * double.Sqrt(2d), cut.GetLength(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public async Task AdjacentChamfersTouchingOrOverlappingFailAsOutOfRange(double before) {
        using PolylineCurve path = new([Point3d.Origin, new(4, 0, 0), new(4, 2, 0), new(8, 2, 0)]);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new CurveEdit.ChamferCorners(before, 1d).Run(ModelGrid.Model, path), RhinoReason.OutOfRange);
        (double firstEnd, double secondStart) = Assert.IsType<(double, double)>(fault.Subject);
        Assert.Equal(5d, firstEnd, ModelGrid.Model.Absolute);
        Assert.Equal(6d - before, secondStart, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task InvoluteRejectsEvenASingleKinkAtAClosedSeam() {
        using NurbsCurve loop = NurbsCurve.Create(periodic: false, 3, [Point3d.Origin, new Point3d(3d, 0d, 0d), new Point3d(0d, 3d, 0d), Point3d.Origin]);
        Assert.NotNull(loop);
        _ = await Expect.FailReasonAsync(new CurveEdit.Involute(loop.Domain.Mid).Run(ModelGrid.Model, loop), RhinoReason.Invalid);
    }

    [Fact]
    public async Task EvoluteRejectsACubicWithAnInteriorInflection() {
        using NurbsCurve cubic = NurbsCurve.Create(
            periodic: false, 3, [new Point3d(-3d, 0d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(1d, 0d, 0d), new Point3d(3d, 3d, 0d)]);
        Assert.NotNull(cubic);
        _ = await Expect.FailReasonAsync(CurveEdit.Evolute.Run(ModelGrid.Model, cubic), RhinoReason.Invalid);
    }

    [Fact]
    public Task ACircularInvoluteUnwindsSignedLengthInBothDirections()
        => Gen.Int[2, 12].Select(Gen.Int[-120, 120]).SampleAsync(static async (radius, step) => {
            double delta = step / 100d;
            const double Start = double.Pi / 2d;
            using ArcCurve circle = new(new Circle(radius)) { Domain = new Interval(0, double.Tau) };
            using Curve unwound = await RhinoHost.RunAsync(new CurveEdit.Involute(Start).Run<Curve>(ModelGrid.Model, circle));
            (double sin, double cos) = double.SinCos(Start + delta);
            Point3d expected = new(radius * (cos + delta * sin), radius * (sin - delta * cos), 0);
            Assert.True(unwound.ClosestPoint(expected, out double parameter));
            RhinoHost.PointsClose(expected, unwound.PointAt(parameter), ModelGrid.Model.Absolute);
        }, iter: 16);
}

public sealed class CurveDivisionTests {
    [Fact]
    public async Task OverlappingAndRepeatedCuttersSplitOnceAtEachDistinctContact() {
        using LineCurve line = new(Point3d.Origin, new Point3d(13, 0, 0)) { Domain = new Interval(7, 33) };
        using LineCurve overlap = new(new Point3d(8, 0, 0), new Point3d(3, 0, 0));
        using LineCurve crossing = new(new Point3d(11, -1, 0), new Point3d(11, 1, 0));
        using Shapes<Curve> split = await RhinoHost.RunAsync(new GeometrySplit.By(crossing, overlap, crossing).Run<Curve>(ModelGrid.Model, line));
        double[] cuts = [0, 3, 8, 11, 13];
        Assert.Equal(cuts.Length - 1, split.Values.Count);
        Assert.All(split.Values, (piece, at) => {
            RhinoHost.PointsClose(new Point3d(cuts[at], 0, 0), piece.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(cuts[at + 1], 0, 0), piece.PointAtEnd, ModelGrid.Model.Absolute);
        });
    }
}
