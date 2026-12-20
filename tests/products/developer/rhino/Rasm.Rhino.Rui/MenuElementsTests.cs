using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Testing;
using Rasm.Presentation.Editing.Properties;
using Xunit;

namespace Rasm.Rhino.Rui.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MenuElementsTests {

    // --- [PLACEMENT]

    [Fact]
    public void FilteringOutEntireGroupsLeavesOneSeparatorBetweenSurvivingCommandsAndNoneAtTheEnds() {
        CommandItem<Macro>.Run hidden = new(new CommandPresentation("Plot") { Platforms = HostPlatforms.Windows }, new Macro("Print", []));
        CommandItem<Macro>.Run open = new("Open", new Macro("Open", []));
        CommandItem<Macro>.Run close = new("Close", new Macro("Close", []));
        MenuExtension extension = MenuExtension.Of(["Tools", "File"], [[hidden], [open], [hidden], [close], [hidden]]).ThrowIfFail() with { Platforms = HostPlatforms.Mac };

        XDocument document = RuiDocument.Of(typeof(MenuElementsTests).Assembly, new RuiFile { Extensions = [extension] }, []).ThrowIfFail();

        XElement[] rows = [.. document.Descendants("menu_item")];
        Assert.Equal(["Open", "separator", "Close"],
            rows.Select(static row => row.Attribute("item_type")?.Value ?? row.Element("text")?.Element("locale_1033")?.Value), StringComparer.Ordinal);
        Assert.All(rows, static row => Assert.Equal("Tools::File", row.Attribute("ExtendRhinoMenu")?.Value));
    }

    [Fact]
    public void ASubmenuCannotConcealALinkToAnExternalToolbar() {
        CommandItem<Macro>.Link external = new("Output", Guid.NewGuid(), Guid.NewGuid());
        CommandItem<Macro>.Menu tools = new("Tools", [[new CommandItem<Macro>.Menu("Files", [[external]])]]);

        Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, new RuiFile { Menus = [tools] }, []), RuiReason.Linked);
    }

    [Fact]
    public void IdenticalDeclarationsPublishOneMenuForRhinoToUpdate() {
        CommandItem<Macro>.Run open = new("Open", new Macro("Open", []));
        RuiFile file = new() { Menus = [new("Files", [[open]]), new("Files", [[open]])] };

        XElement menu = Assert.Single(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []).ThrowIfFail().Descendants("menu"));

        Assert.Equal("Open", Assert.Single(menu.Elements("menu_item")).Element("text")?.Element("locale_1033")?.Value);
    }

    [Fact]
    public void ConflictingMenusCannotShareTheIdentifierRhinoUsesForUpdates() {
        CommandItem<Macro>.Run open = new("Open", new Macro("Open", []));
        CommandItem<Macro>.Run close = new("Close", new Macro("Close", []));
        RuiFile file = new() { Menus = [new("Files", [[open]]), new("Files", [[close]])] };

        Assert.Equal("Files", Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []), RuiReason.Repeated).Subject);
    }

    // --- [COMMANDS]

    [Fact]
    public void TheLastCommandOfAChainedMacroMustAlsoBeRegistered() {
        CommandDefinition missing = new("Publish", new CommandInput.Document(static _ => unitIO));
        CommandItem<Macro>.Run chain = new("Output", new Macro("Save", []) { Then = Some(Macro.Of(missing)) });
        RuiFile file = new() { Menus = [new("Files", [[chain]])] };

        Assert.Equal("Publish", Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, []), RuiReason.Unregistered).Subject);
    }

    [Fact]
    public void AnOldMacroCannotAssignAnOptionRemovedFromTheRegisteredCommand() {
        Property<Placement, bool> centered = Property.Of(static (Placement state) => state.Centered);
        CommandDefinition registered = new("Place", new CommandInput.Document(static _ => unitIO));
        CommandDefinition previous = registered with {
            Input = registered.Input with { Properties = CommandProperties.Of(Some(new Placement(DayOfWeek.Friday, Centered: false)), centered) },
        };
        CommandItem<Macro>.Run place = new("Center", Macro.Of(previous, MacroStep.Of(centered, value: true)));
        RuiFile file = new() { Menus = [new("Placement", [[place]])] };

        Expect.FailedReason(RuiDocument.Of(typeof(MenuElementsTests).Assembly, file, [registered]), RuiReason.Refused);
    }
}
