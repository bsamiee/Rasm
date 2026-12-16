using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CallsTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AHeadlessScriptCannotFallThroughToTheActiveWindow() {
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (int before, Fin<Unit> result, int after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from count in IO.lift(() => active.Objects.Count)
            from result in Calls.Script(doc, "_Line 0,0,0 10,0,0").Map(unit).Try().Run().As()
            select (count, result, active.Objects.Count)));
        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal(before, after);
    }
}
