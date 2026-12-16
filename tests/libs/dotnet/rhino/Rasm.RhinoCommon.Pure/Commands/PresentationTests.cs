using Rasm.RhinoCommon.Commands;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

public sealed class PresentationTests {
    [Fact]
    public async Task ADisabledMenuBlocksItsPrimaryAndNestedChoicesBeforeTheyCanReadADocument() {
        ItemRule closed = new(static _ => IO.pure(false)) { Menus = true };
        ItemRule requiresDocument = new(static _ => IO.fail<bool>(Errors.Cancelled));
        CommandItem<int>.Run primary = new("Preview", 1);
        CommandItem<int>.Choice choices = new("Modes", [new("Fast", 2), new("Full", 3)]) { Enabled = Some(requiresDocument) };
        CommandItem<int>.Menu menu = new("Render", [[choices]]) { Primary = Some(primary), Enabled = Some(closed) };

        Assert.Equal(Seq(1, 2, 3), menu.Runs.Map(static run => run.Action));
        await Assert.AllAsync(menu.Runs, static async run => {
            ItemRule inherited = Assert.Single(run.Enabled.ToSeq());
            Assert.True(inherited.Menus);
            Assert.False(await inherited.Holds(None).RunAsync(TestContext.Current.CancellationToken));
        });
    }
}
