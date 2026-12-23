using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.UI.Notices;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Notices;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class NoticeTests {
    [Fact]
    public async Task OpeningATrayChecksOnlyLinkCommandsAvailableOnThisPlatform() {
        Atom<HashSet<HostPlatforms>> checkedPlatforms = Atom(HashSet<HostPlatforms>());
        Seq<CommandItem<IO<Unit>>> links = Seq(HostPlatforms.Windows, HostPlatforms.Mac).Map<CommandItem<IO<Unit>>>(platform =>
            new CommandItem<IO<Unit>>.Link(platform.PlatformName, Guid.NewGuid(), Guid.NewGuid()) {
                Primary = Some(new CommandItem<IO<Unit>>.Run(new CommandPresentation(platform.PlatformName) { Platforms = platform }, unitIO) {
                    Enabled = Some(new Condition<Option<RhinoDoc>>(_ => checkedPlatforms.SwapIO(held => held.TryAdd(platform)).Map(static _ => true))),
                }),
            });
        await RhinoHost.RunAsync(RhinoHost.Bound(new Notice.Tray(nameof(NoticeTests), [links]).Show()));
        Assert.Equal(OperatingSystem.IsMacOS() ? HostPlatforms.Mac : HostPlatforms.Windows, Assert.Single(checkedPlatforms.Value));
    }
}
