using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RequestTests {
    [Theory]
    [InlineData(false, -1d)]
    [InlineData(false, 0d)]
    [InlineData(false, double.NaN)]
    [InlineData(true, 0d)]
    [InlineData(true, double.PositiveInfinity)]
    public async Task DraggingRejectsANonpositiveOrNonfiniteSnapInItsOwnUnit(bool turn, double value) {
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(doc => {
            GumballSteps steps = turn
                ? new() { Turn = Some(UnitsNet.Angle.FromDegrees(value)) }
                : new() { Move = Some(UnitsNet.Length.FromMillimeters(value)) };
            GumballRequest request = new(new() { Plane = Plane.WorldXY }, []) { Steps = Some(steps) };
            return Prompt.Of(nameof(GumballMove), request).Ask(doc);
        }), RhinoReason.OutOfRange);
        Assert.IsType(turn ? typeof(UnitsNet.Angle) : typeof(UnitsNet.Length), failure.Subject);
    }

    [Fact]
    public async Task ADragRhinoRunsWholeRefusesDirectionsBeforeOpeningTheNativeTool()
        => await Expect.FailReasonAsync(RhinoHost.Headless(static doc => Prompt.Of(nameof(GumballMove),
            new GumballRequest(new() { Plane = Plane.WorldXY }, []) {
                Steps = None,
                Directions = Some<GumballDirections>(new GumballDirections.Compass(Vector3d.XAxis, -Vector3d.XAxis, Vector3d.YAxis, -Vector3d.YAxis, Vector3d.ZAxis)),
            }).Ask(doc)), RhinoReason.Invalid);

    [Fact]
    public async Task ACurveCannotEnterTheMeshOrSubdivisionEdgeSlider() {
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
            use(static () => new LineCurve(Point3d.Origin, new Point3d(1, 0, 0)))
                .Bind(curve => Prompt.Of(nameof(EdgeSlide), new EdgeSlideRequest<LineCurve>(curve, [])).Ask(doc)).Bracket()), RhinoReason.Mismatched);
        Assert.Equal(ObjectType.Curve, failure.Subject);
    }
}
