using System.Xml.Linq;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.PlugIns.Toolbars;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MenuElementsTests {

    // --- [PLACEMENT]

    [Fact]
    public void FilteringOutEntireGroupsLeavesOneSeparatorBetweenSurvivingCommandsAndNoneAtTheEnds() {
        CommandItem<Macro> hidden = new(new CommandPresentation("Plot") { Platforms = HostPlatforms.Windows }, new Macro("Print"));
        CommandItem<Macro> open = new("Open", new Macro("Open"));
        CommandItem<Macro> close = new("Close", new Macro("Close"));
        MenuExtension extension = new(["Tools", "File"], [[hidden], [open], [hidden], [close], [hidden]]) { Platforms = HostPlatforms.Mac };

        XDocument document = RuiDocument.Of(typeof(MenuElementsTests).Assembly, new RuiFile { Extensions = [extension] }, []).ThrowIfFail();

        XElement[] rows = [.. document.Descendants("menu_item")];
        Assert.Equal(["Open", "separator", "Close"],
            rows.Select(static row => row.Attribute("item_type")?.Value ?? row.Element("text")?.Element("locale_1033")?.Value), StringComparer.Ordinal);
        Assert.All(rows, static row => Assert.Equal("Tools::File", row.Attribute("ExtendRhinoMenu")?.Value));
    }

    [Fact]
    public void ASubmenuCannotConcealALinkToAnExternalToolbar() {
        CommandItem<Macro> external = new("Output") { Link = Some((Guid.NewGuid(), Guid.NewGuid())) };
        CommandItem<Macro> tools = new("Tools") { Groups = [[new("Files") { Groups = [[external]] }]] };

        Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, new RuiFile { Menus = [tools] }, []), RuiReason.Linked);
    }

    [Fact]
    public void IdenticalDeclarationsPublishOneMenuForRhinoToUpdate() {
        CommandItem<Macro> open = new("Open", new Macro("Open"));
        RuiFile file = new() { Menus = [new("Files") { Groups = [[open]] }, new("Files") { Groups = [[open]] }] };

        XElement menu = Assert.Single(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []).ThrowIfFail().Descendants("menu"));

        Assert.Equal("Open", Assert.Single(menu.Elements("menu_item")).Element("text")?.Element("locale_1033")?.Value);
    }

    [Fact]
    public void ConflictingMenusCannotShareTheIdentifierRhinoUsesForUpdates() {
        CommandItem<Macro> open = new("Open", new Macro("Open"));
        CommandItem<Macro> close = new("Close", new Macro("Close"));
        RuiFile file = new() { Menus = [new("Files") { Groups = [[open]] }, new("Files") { Groups = [[close]] }] };

        Assert.Equal("Files", Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []), RuiReason.Repeated).Subject);
    }

    // --- [COMMANDS]

    [Fact]
    public void TheLastCommandOfAChainedMacroMustAlsoBeRegistered() {
        CommandDefinition missing = new("Publish", static _ => unitIO);
        CommandItem<Macro> chain = new("Output", new Macro("Save") { Then = Some(Macro.Of(missing)) });
        RuiFile file = new() { Menus = [new("Files") { Groups = [[chain]] }] };

        Assert.Equal("Publish", Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []), RuiReason.Unregistered).Subject);
    }

    [Fact]
    public void AnOldMacroCannotAssignAnOptionRemovedFromTheRegisteredCommand() {
        Property<Placement, bool> centered = Property.Of(static (Placement state) => state.Centered);
        CommandDefinition registered = new("Place", static _ => unitIO);
        CommandDefinition previous = registered.Offering(centered);
        CommandItem<Macro> place = new("Center", Macro.Of(previous, MacroStep.Of(centered, value: true)));
        RuiFile file = new() { Menus = [new("Placement") { Groups = [[place]] }] };

        Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, [registered]), RuiReason.Refused);
    }
}
