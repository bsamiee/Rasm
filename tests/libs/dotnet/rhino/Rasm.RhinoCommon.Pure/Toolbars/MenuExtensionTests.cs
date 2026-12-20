using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Toolbars;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MenuExtensionTests {

    // --- [ENTRIES]

    [Fact]
    public void AChoiceNarrowsItsMembersToTheSupportedPlatformsAndKeepsRadioMarksInsideItsSubmenu() {
        CommandItem<Macro>.Run both = new("Edges", new Macro("ShowEdges", []));
        CommandItem<Macro>.Run windows = new(new CommandPresentation("Print") { Platforms = HostPlatforms.Windows }, new Macro("Print", []));
        CommandItem<Macro>.Choice choice = new(new CommandPresentation("Mode") { Platforms = HostPlatforms.Mac }, [windows, both]);
        CommandItem<Macro>.Menu nested = new("Inspect", [[choice]]);
        MenuExtension extension = MenuExtension.Of(["View", "Tools"], [[windows], [nested]]).ThrowIfFail();

        Assert.Collection(MenuEntry.Of(Guid.NewGuid(), extension),
            static row => {
                MenuEntry<Macro>.Item item = Assert.IsType<MenuEntry<Macro>.Item>(row);
                Assert.Equal(MenuMark.Check, item.Mark);
            },
            static row => Assert.IsType<MenuEntry<Macro>.Separator>(row),
            static row => {
                MenuEntry<Macro>.Submenu submenu = Assert.IsType<MenuEntry<Macro>.Submenu>(row);
                MenuEntry<Macro>.Item item = Assert.IsType<MenuEntry<Macro>.Item>(Assert.Single(submenu.Children));
                Assert.Equal(submenu.Id, item.Menu);
                Assert.Equal(MenuMark.Radio, item.Mark);
                Assert.Equal("ShowEdges", item.Run.Action.Command);
                Assert.Equal(HostPlatforms.Mac, item.Run.Presentation.Platforms);
            });
    }

    [Fact]
    public void TheSameRunAtTwoInsertionPathsHasDistinctIdsThatSurviveRelabeling() {
        Guid file = Guid.NewGuid();
        CommandItem<Macro>.Run run = new("Inspect", new Macro("ShowEdges", []));
        MenuExtension first = MenuExtension.Of(["View", "Tools"], [[run]]).ThrowIfFail();
        MenuExtension second = MenuExtension.Of(["Edit", "Tools"], [[run]]).ThrowIfFail();
        MenuExtension renamed = MenuExtension.Of(first.Path, [[run with { Presentation = "Check" }]]).ThrowIfFail();

        Guid id = Assert.Single(MenuEntry.Of(file, first)).Id;
        Assert.NotEqual(id, Assert.Single(MenuEntry.Of(file, second)).Id);
        Assert.Equal(id, Assert.Single(MenuEntry.Of(file, renamed)).Id);
    }

    // --- [INSERTION]

    [Fact]
    public void ATopLevelMenuAloneDoesNotIdentifyAnInsertionPoint() => Expect.FailedReason(MenuExtension.Of(["View"], []), RhinoReason.Invalid);
}
