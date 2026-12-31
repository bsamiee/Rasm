using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Gumballs;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RequestTests {
    [Theory]
    [InlineData(-1d)]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task DraggingRejectsANonpositiveOrNonfiniteStepInItsOwnUnit(double value) {
        Error refusal = await Dragged(request => request with {
            Steps = Some(new GumballSteps { Move = Some(UnitsNet.Length.FromMillimeters(value)), Turn = Some(UnitsNet.Angle.FromDegrees(value)), Scale = Some(value) }),
        }).RequireFailureAsync();

        Seq<Fault<RhinoReason>> faults = refusal.Failures<Fault<RhinoReason>>();
        Assert.All(faults, static fault => Assert.Equal(RhinoReason.OutOfRange, fault.Reason));
        Assert.Equal([typeof(UnitsNet.Length), typeof(UnitsNet.Angle), typeof(double)], faults.Map(static fault => fault.Subject?.GetType()));
    }

    [Fact]
    public async Task ADragRhinoRunsWholeRefusesDirectionsBeforeOpeningTheNativeTool()
        => await Expect.FailReasonAsync(Dragged(static request => request with {
            Steps = None,
            Directions = Some(GumballDirections.Compass(Vector3d.XAxis, -Vector3d.XAxis, Vector3d.YAxis, -Vector3d.YAxis, Vector3d.ZAxis)),
        }), RhinoReason.Invalid);

    private static IO<GumballMove> Dragged(Func<GumballRequest, GumballRequest> change)
        => RhinoHost.Headless(doc => Prompt.Of(nameof(GumballMove), change(new GumballRequest(new() { Plane = Plane.WorldXY }))).Ask(doc));
}
