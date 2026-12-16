using Rasm.RhinoCommon.Commands;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PresentationTests {
    [Fact]
    public async Task ADisabledMenuBlocksItsPrimaryAndNestedChoicesBeforeTheyCanReadADocument() {
        ItemRule closed = new(static _ => IO.pure(false)) { Menus = true };
        ItemRule requiresDocument = new(static document => document.Match(
            Some: static _ => IO.pure(true),
            None: static () => throw new InvalidOperationException("This choice requires an open document.")));
        CommandItem<int>.Run primary = new("Preview", 1);
        CommandItem<int>.Choice choices = new("Modes", [new("Fast", 2), new("Full", 3)]) { Enabled = Some(requiresDocument) };
        CommandItem<int>.Menu menu = new("Render", [[choices]]) { Primary = Some(primary), Enabled = Some(closed) };

        Seq<CommandItem<int>.Run> commands = menu.Runs;
        Assert.Equal(Seq(1, 2, 3), commands.Map(static run => run.Action));
        await Assert.AllAsync(commands, static async run =>
            Assert.False((await run.Read(None).RunAsync(TestContext.Current.CancellationToken)).Enabled));
    }
}
