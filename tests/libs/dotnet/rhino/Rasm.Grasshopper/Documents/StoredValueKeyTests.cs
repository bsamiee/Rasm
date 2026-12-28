using Grasshopper2;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoredValueKeyTests(Fixtures fixtures) {
    [Fact]
    public async Task ANameGrasshopperRefusesInASettingsFileStoresAndANewerValueIsNeverReplaced() {
        string path = await fixtures.PathAsync("studio.ghs");
        StoredValueKey<int> current = new("Façade & roof: row height (mm)");
        StoredValueKey<int> newer = current with { Form = current.Form with { Version = 2 } };
        await RhinoHost.RunAsync(
            from written in new SettingsFile(path).Write(current, 75)
            from read in new SettingsFile(path).Read(current)
            from raised in new SettingsFile(path).Write(newer, 90)
            from refused in new SettingsFile(path).Write(current, 60).Try().Run().As()
            from kept in new SettingsFile(path).Read(newer)
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Unreadable);
                Assert.Equal((Some(75), Some(90)), (read.Present, kept.Present));
            })
            select unit);
    }
}
