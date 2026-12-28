using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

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
    [InlineData(double.Pi / 2d - 0.01d)]
    [InlineData(double.Pi + 0.01d)]
    public async Task ACloudRefusesBulgesOutsideAQuarterToAHalfTurn(double angle) {
        using ArcCurve boundary = new(new Circle(Plane.WorldXY, 5d));
        _ = await Expect.FailReasonAsync(new CurveEdit.RevisionCloud(angle) { Arcs = Some(12) }.Run(ModelGrid.Model, boundary), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(8, double.Pi / 2d)]
    [InlineData(12, double.Pi)]
    public async Task ACloudAtEitherAngleLimitHasTheLengthOfItsCircularArcs(int count, double angle) {
        using ArcCurve circle = new(new Circle(Plane.WorldXY, 5d));
        CurveEdit.RevisionCloud revision = new(angle) { Arcs = Some(count) };
        using Curve cloud = await RhinoHost.RunAsync(revision.Run(ModelGrid.Model, circle));
        double radius = 5d * double.Sin(double.Pi / count) / double.Sin(angle / 2d);
        Assert.True(cloud.IsClosed);
        Assert.Equal(count * radius * angle, cloud.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ClosedRectangleChamfersAllFourCornersIncludingItsOriginalSeam() {
        using Curve rectangle = new PolylineCurve([Point3d.Origin, new Point3d(8d, 0d, 0d), new Point3d(8d, 5d, 0d), new Point3d(0d, 5d, 0d), Point3d.Origin]);
        using Curve chamfered = await RhinoHost.RunAsync(new CurveEdit.ChamferCorners(1d, 2d).Run(ModelGrid.Model, rectangle));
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
        using Curve cut = await RhinoHost.RunAsync(new CurveEdit.ChamferCorners(1d, 1d).Run(ModelGrid.Model, path));
        Assert.Equal(6.5d + 2d * double.Sqrt(2d), cut.GetLength(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public async Task AdjacentChamfersTouchingOrOverlappingFailAsOutOfRange(double before) {
        using Curve path = new PolylineCurve([Point3d.Origin, new Point3d(4d, 0d, 0d), new Point3d(4d, 2d, 0d), new Point3d(8d, 2d, 0d)]);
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
        using NurbsCurve cubic = NurbsCurve.Create(periodic: false, 3, [new Point3d(-3d, 0d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(1d, 0d, 0d), new Point3d(3d, 3d, 0d)]);
        Assert.NotNull(cubic);
        _ = await Expect.FailReasonAsync(new CurveEdit.Evolute().Run(ModelGrid.Model, cubic), RhinoReason.Invalid);
    }

    [Fact]
    public Task ACircularInvoluteUnwindsSignedLengthInBothDirections()
        => Gen.Int[2, 12].Select(Gen.Int[-120, 120]).SampleAsync(static async (radius, step) => {
            double delta = step / 100d;
            const double Start = double.Pi / 2d;
            using ArcCurve circle = new(new Circle(radius)) { Domain = new Interval(0, double.Tau) };
            using Curve unwound = await RhinoHost.RunAsync(new CurveEdit.Involute(Start).Run(ModelGrid.Model, circle));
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
        using Shapes<Curve> split = await RhinoHost.RunAsync(new CurveDivision.By(crossing, overlap, crossing).Run(ModelGrid.Model, line));
        double[] cuts = [0, 3, 8, 11, 13];
        Assert.Equal(cuts.Length - 1, split.Values.Count);
        Assert.All(split.Values, (piece, at) => {
            RhinoHost.PointsClose(new Point3d(cuts[at], 0, 0), piece.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(cuts[at + 1], 0, 0), piece.PointAtEnd, ModelGrid.Model.Absolute);
        });
    }
}
