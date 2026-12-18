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

    [Theory]
    [InlineData(-1d)]
    [InlineData(-0.5d)]
    [InlineData(0.5d)]
    [InlineData(1d)]
    public async Task APointWithinThePlaneToleranceProjectsOntoThePlane(double factor) {
        PlanarSubject input = new(Plane.WorldYZ) { Points = [new(factor * ModelGrid.Model.Absolute, 7, -3)] };
        PlanarEnclosure enclosure = await RhinoHost.RunAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input));
        Assert.Equal(new Point3d(0, 7, -3), Assert.IsType<PlanarEnclosure.Single>(enclosure).Location);
    }

    [Theory]
    [InlineData(-1d)]
    [InlineData(1d)]
    public async Task APointBeyondThePlaneToleranceIdentifiesItsInput(double sign) {
        double offset = sign * double.BitIncrement(ModelGrid.Model.Absolute);
        PlanarSubject input = new(Plane.WorldYZ) { Points = [Point3d.Origin, new(offset, 7, -3)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(PlanarEnclosure.LeastArea(ModelGrid.Model, input), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(offset, fault.Subject);
    }
}
