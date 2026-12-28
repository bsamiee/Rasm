using Grasshopper2.Framework;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.Grasshopper.Tests.PlugIns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InstalledPluginsTests {
    [Fact]
    public async Task EveryMissingCoreRequirementFailsUnavailableBeforePackageRestoration() {
        (Guid Id, string Name, Version Version) solver = (Guid.NewGuid(), "Solver", new(1, 0));
        (Guid Id, string Name, Version Version) canvas = (Guid.NewGuid(), "Canvas", new(2, 1));
        PluginRequirements required = new([.. Seq(solver, canvas).Map(static part => new PluginRequirement(part.Id, part.Name, part.Version, core: true, [Guid.NewGuid()]))]);
        Seq<Fault<RhinoReason>> missing = (await RhinoHost.RunSafeAsync(required.Restore(fleeting: true))).RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.All(missing, static fault => Assert.Equal(Some(RhinoReason.Unavailable), fault.Reason));
        Assert.Equal(Seq<object?>(solver, canvas), missing.Map(static fault => fault.Subject));
    }
}
