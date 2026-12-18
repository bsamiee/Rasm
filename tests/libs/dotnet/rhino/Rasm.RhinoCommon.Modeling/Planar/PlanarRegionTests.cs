using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Planar;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Planar;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlanarRegionTests {

    // --- [RINGS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AnOpenRingIdentifiesWhetherTheBoundaryOrAHoleNeedsToBeClosed(bool hole) {
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(0, 6), new Interval(0, 5)).ToPolyline());
        using PolylineCurve closedHole = new(new Rectangle3d(Plane.WorldXY, new Interval(1, 2), new Interval(1, 2)).ToPolyline());
        using LineCurve open = new(new Point3d(3, 1, 0), new Point3d(4, 2, 0));
        Fault<RhinoReason> fault = Expect.FailedReason(
            PlanarRegion.Validated(hole ? boundary : open, hole ? [closedHole, open] : []), RhinoReason.Invalid);
        Assert.Equal(hole ? nameof(PlanarRegion.Holes) : nameof(PlanarRegion.Boundary), fault.Subject);
        Assert.Equal(hole ? Some(1) : Option<int>.None, fault.Index);
    }

    // --- [PLANAR_TOLERANCE]

    [Fact]
    public Task APointWithinThePlaneToleranceProjectsOntoThePlane()
        => Gen.Bool.Select(Gen.Int[2, 10]).SampleAsync(static async (positive, factor) => {
            (Point3d planar, PlanarSubject input) = Offset(positive, 1d / factor);
            Fin<PlanarEnclosure> result = await RhinoHost.RunSafeAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input));
            RhinoHost.PointsClose(planar, Assert.IsType<PlanarEnclosure.Single>(result.ThrowIfFail()).Location, ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public Task APointBeyondThePlaneToleranceIdentifiesItsInput()
        => Gen.Bool.Select(Gen.Int[2, 10]).SampleAsync(static async (positive, factor) => {
            (_, PlanarSubject input) = Offset(positive, factor);
            Fin<PlanarEnclosure> result = await RhinoHost.RunSafeAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input));
            Assert.Equal(Some(1), Expect.FailedReason(result, RhinoReason.OutOfRange).Index);
        }, iter: 12);

    private static (Point3d Planar, PlanarSubject Input) Offset(bool positive, double tolerances) {
        Plane plane = new(new Point3d(5, -7, 3), Vector3d.YAxis, Vector3d.ZAxis);
        Point3d planar = plane.PointAt(7d, -3d);
        double offset = (positive ? 1d : -1d) * ModelGrid.Model.Absolute * tolerances;
        return (planar, new PlanarSubject(plane) { Points = [planar, planar + offset * plane.ZAxis] });
    }
}
