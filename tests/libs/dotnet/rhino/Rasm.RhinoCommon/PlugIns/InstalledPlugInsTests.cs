using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InstalledPlugInsTests {
    [Fact]
    public async Task LoadProtectionTakesNoChangeOnceAPlugInIsLoadedAndNoneForAnUnknownOne() {
        PlugInInfo loaded = (await RhinoHost.RunAsync(InstalledPlugIns.Find(loaded: true)))[0];
        bool silent = await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(loaded.Id).Read);

        await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(loaded.Id).Write(silent));
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(loaded.Id).Write(!silent), RhinoReason.Unavailable);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(Guid.NewGuid()).Write(value: true), RhinoReason.Missing);

        Assert.Equal(silent, await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(loaded.Id).Read));
    }
}
