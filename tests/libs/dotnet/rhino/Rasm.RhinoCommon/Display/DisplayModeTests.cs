using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DisplayModeTests {
    [Fact]
    public async Task AFailedDrawingReleasesItsTemporaryModeWithoutRemovingTheOuterMode() {
        DisplayModeDefinition outer = new(nameof(DisplayModeTests), DisplayModeDescription.ShadedId);
        await RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(outer, parent =>
            from child in IO.lift(() => DisplayModes.Temporary<Unit>(outer with { Base = parent, Name = Guid.NewGuid().ToString() },
                id => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).RunSafe())
            let removed = Assert.IsType<Guid>(Expect.FailedReason(child, RhinoReason.Declined).Subject)
            from observed in IO.lift(() => {
                Assert.NotEqual(parent, removed);
                using DisplayModeDescription held = DisplayModeDescription.GetDisplayMode(parent);
                Assert.NotNull(held);
                using DisplayModeDescription? dropped = DisplayModeDescription.GetDisplayMode(removed);
                Assert.Null(dropped);
            })
            select unit)));
    }
}
