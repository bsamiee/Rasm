using Rasm.RhinoCommon.Commands;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PresentationTests {
    [Fact]
    public Task ADisabledMenuBlocksItsPrimaryAndNestedChoicesBeforeTheyCanReadADocument() {
        Condition<Option<RhinoDoc>> closed = new(static _ => IO.pure(value: false)) { Menus = true };
        Condition<Option<RhinoDoc>> requiresDocument = new(static document => document.Match(
            Some: static _ => IO.pure(value: true),
            None: static () => throw new InvalidOperationException("This choice requires an open document.")));
        CommandItem<int>.Run primary = new("Preview", 1);
        CommandItem<int>.Choice choices = new("Modes", [new("Fast", 2), new("Full", 3)]) { Enabled = Some(requiresDocument) };
        CommandItem<int>.Menu menu = new("Render", [[choices]]) { Primary = Some(primary), Enabled = Some(closed) };

        Seq<CommandItem<int>.Run> commands = menu.Runs;
        Assert.Equal(Seq(1, 2, 3), commands.Map(static run => run.Action));
        return Assert.AllAsync(commands, static async run =>
            Assert.False((await run.Read(None).RunAsync(TestContext.Current.CancellationToken)).Enabled));
    }
}
