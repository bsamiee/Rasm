using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Testing;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Toolbars;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CommandMenuTests {
    private static Seq<CommandItem<int>> Lines(MenuEntry<int> entry) => entry.Children.IsEmpty ? entry.Item.ToSeq() : entry.Children.Bind(Lines);

    [Fact]
    public Task ADisabledMenuBlocksItsPrimaryAndNestedChoicesBeforeTheyCanReadADocument() {
        Condition<Option<RhinoDoc>> closed = new(static _ => IO.pure(value: false));
        Condition<Option<RhinoDoc>> unread = new(static _ => throw new InvalidOperationException("The menu around this choice is disabled."));
        CommandItem<int> menu = new("Render", 1) {
            Groups = [[new("Modes") { Groups = [[new("Fast", 2), new("Full", 3)]], Exclusive = true, Enabled = Some(unread) }]],
            Enabled = Some(closed),
        };

        Seq<CommandItem<int>> commands = MenuEntry.Projected(Guid.Empty, [[menu]]).Bind(Lines);
        Assert.Equal(Seq(1, 2, 3), commands.Choose(static item => item.Action));
        return Assert.AllAsync(commands, static async item =>
            Assert.False((await item.Read(None).RunAsync(TestContext.Current.CancellationToken)).Enabled));
    }

    [Fact]
    public void AChoiceNarrowsItsMembersToTheSupportedPlatformsAndKeepsRadioMarksInsideItsSubmenu() {
        CommandItem<Macro> both = new("Edges", new Macro("ShowEdges"));
        CommandItem<Macro> windows = new(new CommandPresentation("Print") { Platforms = HostPlatforms.Windows }, new Macro("Print"));
        CommandItem<Macro> choice = new(new CommandPresentation("Mode") { Platforms = HostPlatforms.Mac }) { Groups = [[windows, both]], Exclusive = true };
        MenuExtension extension = new(["View", "Tools"], [[windows], [new("Inspect") { Groups = [[choice]] }]]);

        Assert.Collection(MenuEntry.Of(Guid.NewGuid(), extension),
            static row => Assert.False(row.Exclusive),
            static row => Assert.True(row.Item.IsNone),
            static row => {
                MenuEntry<Macro> entry = Assert.Single(row.Children);
                Assert.Equal((row.Id, true), (entry.Menu, entry.Exclusive));
                Assert.Equal(Some(HostPlatforms.Mac), entry.Item.Map(static item => item.Presentation.Platforms));
                Assert.Equal(Some("ShowEdges"), entry.Item.Bind(static item => item.Action).Map(static macro => macro.Command));
            });
    }

    [Fact]
    public void TheSameItemAtTwoInsertionPathsHasDistinctIdsThatSurviveRelabeling() {
        Guid file = Guid.NewGuid();
        CommandItem<Macro> item = new("Inspect", new Macro("ShowEdges"));
        MenuExtension first = new(["View", "Tools"], [[item]]);

        Guid id = Assert.Single(MenuEntry.Of(file, first)).Id;
        Assert.NotEqual(id, Assert.Single(MenuEntry.Of(file, first with { Path = ["Edit", "Tools"] })).Id);
        Assert.Equal(id, Assert.Single(MenuEntry.Of(file, first with { Groups = [[item with { Presentation = "Check" }]] })).Id);
    }

    [Fact]
    public void ATopLevelMenuAloneDoesNotIdentifyAnInsertionPoint() => Expect.FailedReason(new MenuExtension(["View"], []).Validate(), RhinoReason.Invalid);
}
