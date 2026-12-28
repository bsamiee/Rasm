using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Toolbars;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MenuExtensionTests {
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
                Assert.Equal(row.Id, entry.Menu);
                Assert.True(entry.Exclusive);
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
