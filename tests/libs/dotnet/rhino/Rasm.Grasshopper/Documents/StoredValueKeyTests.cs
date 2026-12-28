using Grasshopper2;
using Rasm.Grasshopper.Documents;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoredValueKeyTests(Fixtures fixtures) {
    [Fact]
    public async Task ANameGrasshopperRefusesStillStoresItsValueInASettingsFile() {
        string path = await fixtures.PathAsync("studio.ghs");
        StoredValueKey<int> height = new("Façade & roof: row height (mm)");
        await RhinoHost.RunAsync(
            from written in new SettingsFile(path).Write(height, 75)
            from read in new SettingsFile(path).Read(height)
            from observed in IO.lift(() => Assert.Equal(Some(75), read.Present))
            select unit);
    }
}
