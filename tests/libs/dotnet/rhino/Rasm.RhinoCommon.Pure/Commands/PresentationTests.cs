using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PresentationTests {
    private static Seq<CommandItem<int>> Lines(MenuEntry<int> entry) => entry.Children.IsEmpty ? entry.Item.ToSeq() : entry.Children.Bind(Lines);

    [Fact]
    public Task ADisabledMenuBlocksItsPrimaryAndNestedChoicesBeforeTheyCanReadADocument() {
        Condition<Option<RhinoDoc>> closed = new(static _ => IO.pure(value: false)) { Menus = true };
        Condition<Option<RhinoDoc>> requiresDocument = new(static document => document.Match(
            Some: static _ => IO.pure(value: true),
            None: static () => throw new InvalidOperationException("This choice requires an open document.")));
        CommandItem<int> menu = new("Render", 1) {
            Groups = [[new("Modes") { Groups = [[new("Fast", 2), new("Full", 3)]], Exclusive = true, Enabled = Some(requiresDocument) }]],
            Enabled = Some(closed),
        };

        Seq<CommandItem<int>> commands = MenuEntry.Projected(Guid.Empty, [[menu]]).Bind(Lines);
        Assert.Equal(Seq(1, 2, 3), commands.Choose(static item => item.Action));
        return Assert.AllAsync(commands, static async item =>
            Assert.False((await item.Read(None).RunAsync(TestContext.Current.CancellationToken)).Enabled));
    }
}
