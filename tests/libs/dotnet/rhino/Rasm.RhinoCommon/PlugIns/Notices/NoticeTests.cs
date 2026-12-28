using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns.Notices;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class NoticeTests {
    [Fact]
    public async Task OpeningATrayChecksOnlyLinkCommandsAvailableOnThisPlatform() {
        Atom<HashSet<HostPlatforms>> checkedPlatforms = Atom(HashSet<HostPlatforms>());
        Seq<CommandItem<IO<Unit>>> links = Seq(HostPlatforms.Windows, HostPlatforms.Mac).Map(platform =>
            new CommandItem<IO<Unit>>(new CommandPresentation(platform.PlatformName) { Platforms = platform }, unitIO) {
                Link = Some((Guid.NewGuid(), Guid.NewGuid())),
                Enabled = Some(new Condition<Option<RhinoDoc>>(_ => checkedPlatforms.SwapIO(held => held.TryAdd(platform)).Map(static _ => true))),
            });
        await RhinoHost.RunAsync(RhinoHost.Bound(Notice.Tray(nameof(NoticeTests), [links])));
        Assert.Equal(OperatingSystem.IsMacOS() ? HostPlatforms.Mac : HostPlatforms.Windows, Assert.Single(checkedPlatforms.Value));
    }
}
