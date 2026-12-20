using System.ComponentModel;
using System.Globalization;
using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Testing;
using Rasm.Presentation.Editing.Properties;
using Rhino;
using Xunit;

namespace Rasm.Rhino.Rui.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Placement(DayOfWeek Day, [property: Description("from the middle")] bool Centered);

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ToolbarElementsTests {

    // --- [TABS]

    [Fact]
    public void EachContainerOwnsAnIndependentToolbarButSharesTheUnderlyingMacro()
        => Assert.All(Enumerable.Range(1, 8), static count => {
            CommandItem<Macro>.Run action = new("Plot", new Macro("Print", []));
            ToolbarDefinition bar = new("Output", [[action]]);
            ToolbarDefinition tools = new("Tools", [[action]]);
            RuiFile file = new() {
                Containers = toSeq(Enumerable.Range(0, count)).Map(index =>
                    new ToolbarContainer(string.Create(CultureInfo.InvariantCulture, $"Layout{index}"),
                        IterableNE.create(new ToolbarTab(tools), new ToolbarTab(bar) { AsMenu = index is 0 })) {
                        Selected = Some(bar),
                    }),
            };

            XDocument document = RuiDocument.Of(typeof(ToolbarElementsTests).Assembly, file, []).ThrowIfFail();

            Guid command = (Guid)Assert.Single(document.Descendants("macro_item").Attributes("guid"));
            Guid[] references = [.. document.Descendants("tool_bar_group").Select(static (group, index) => {
                XElement tab = Assert.Single(group.Elements("tool_bar_group_item"), static row => row.Element("text")?.Element("locale_1033")?.Value is "Output");
                Assert.Equal(index is 0, (bool)Assert.Single(tab.Attributes("as_menu")));
                Assert.Equal((Guid)Assert.Single(tab.Attributes("guid")), (Guid)Assert.Single(group.Attributes("active_tool_bar_group")));
                return Guid.Parse(Assert.Single(tab.Elements("tool_bar_id")).Value);
            })];
            Assert.Equal(count, references.Length);
            Assert.Distinct(references);
            Assert.All(references, id => {
                XElement owned = Assert.Single(document.Descendants("tool_bar"), toolbar => (Guid?)toolbar.Attribute("guid") == id);
                Assert.Equal("Output", owned.Element("text")?.Element("locale_1033")?.Value);
                Assert.Equal(command, (Guid)Assert.Single(owned.Descendants("left_macro_id")));
            });
        });

    [Fact]
    public void APlatformRestrictionReachesTheInnermostSidebarWithoutLeavingADanglingTab() {
        CommandItem<Macro>.Run item = new("Plot", new Macro("Print", []));
        CommandItem<Macro>.Run windows = item with { Presentation = item.Presentation with { Platforms = HostPlatforms.Windows } };
        ToolbarDefinition output = new("Output", [[item]]);
        ToolbarDefinition queue = new("Queue", [[windows]]);
        ToolbarDefinition tools = new("Tools", [[item]]);
        Guid sidebarTab = Guid.NewGuid();
        ToolbarContainer sidebar = new("Side", IterableNE.create(new ToolbarTab(output) { Identity = Some(sidebarTab) }, new ToolbarTab(queue)));
        ToolbarContainer owner = new(new CommandPresentation("Layout") { Platforms = HostPlatforms.Mac }, IterableNE.create(new ToolbarTab(tools) { Sidebar = Some(sidebar) }));

        XDocument document = RuiDocument.Of(typeof(ToolbarElementsTests).Assembly, new RuiFile { Containers = [owner] }, []).ThrowIfFail();

        Guid linked = (Guid)Assert.Single(document.Descendants("sidebar"));
        XElement group = Assert.Single(document.Descendants("tool_bar_group"), row => (Guid?)row.Attribute("guid") == linked);
        Assert.Equal(sidebarTab, (Guid)Assert.Single(group.Elements("tool_bar_group_item").Attributes("guid")));
        Guid bar = (Guid)Assert.Single(group.Descendants("tool_bar_id"));
        XElement reached = Assert.Single(document.Descendants("tool_bar"), row => (Guid?)row.Attribute("guid") == bar);
        Assert.Equal("Mac", reached.Attribute("platforms")?.Value);
        Assert.Equal("Output", reached.Element("text")?.Element("locale_1033")?.Value);
    }

    // --- [CLICKS]

    [Fact]
    public void EachPlatformOpensTheSameFlyoutButRunsItsFirstAvailableCommand() {
        CommandItem<Macro>.Run windows = new(new CommandPresentation("Print") { Platforms = HostPlatforms.Windows }, new Macro("Print", []));
        CommandItem<Macro>.Run both = new("Preview", new Macro("PrintDisplay", []));
        CommandItem<Macro>.Choice choice = new("Output", [windows, both]);
        RuiFile file = new() { Toolbars = [new("Layout", [[choice]])] };

        XDocument document = RuiDocument.Of(typeof(ToolbarElementsTests).Assembly, file, []).ThrowIfFail();

        XElement[] buttons = [.. document.Descendants("tool_bar_item").Where(static item => item.Element("link") is not null)];
        Guid flyout = Assert.Single(buttons.Select(static button => (Guid)Assert.Single(button.Elements("link"))).Distinct());
        Assert.Single(document.Descendants("tool_bar"), bar => (Guid?)bar.Attribute("guid") == flyout);
        Assert.All(Seq<(string Platform, string Script)>(("Win", "! _Print"), ("Mac", "! _PrintDisplay")), expected => {
            XElement button = Assert.Single(buttons, item => string.Equals(item.Attribute("platforms")?.Value, expected.Platform, StringComparison.Ordinal));
            Guid command = (Guid)Assert.Single(button.Elements("left_macro_id"));
            Assert.Equal(expected.Script, Assert.Single(document.Descendants("macro_item"), row => (Guid?)row.Attribute("guid") == command).Element("script")?.Value);
        });
    }

    [Fact]
    public void TheAlternateClickExplainsTheExtraOptionItAppliesToTheSameDay() {
        Property<Placement, DayOfWeek> day = Property.Of(static (Placement state) => state.Day);
        Property<Placement, bool> centered = Property.Of(static (Placement state) => state.Centered);
        CommandDefinition command = new("Place", new CommandInput.Document(static _ => unitIO) {
            Properties = CommandProperties.Of(Some(new Placement(DayOfWeek.Friday, Centered: false)), day, centered),
        });
        ToolbarDefinition bar = new("Days", (PropertyItems.Of(command, day) with {
            Stops = [DayOfWeek.Monday],
            Alternate = [centered.To(value: true)],
            Presented = static value => new CommandPresentation(value.ToString()) { Help = "Monday, at its start" },
        }).Groups);

        XDocument document = RuiDocument.Of(typeof(ToolbarElementsTests).Assembly, new RuiFile { Toolbars = [bar] }, [command]).ThrowIfFail();

        XElement button = Assert.Single(document.Descendants("tool_bar_item"));
        Assert.All(Seq<(string Click, string Script, string Help)>(
            ("left_macro_id", "! _Place _Day=_Monday", "Monday, at its start"),
            ("right_macro_id", "! _Place _Day=_Monday _Centered=_Yes", "Monday, at its start, from the middle")), expected => {
                Guid id = (Guid)Assert.Single(button.Elements(expected.Click));
                XElement macro = Assert.Single(document.Descendants("macro_item"), row => (Guid?)row.Attribute("guid") == id);
                Assert.Equal(expected.Script, macro.Element("script")?.Value);
                Assert.Equal(expected.Help, macro.Element("tooltip")?.Element("locale_1033")?.Value);
                Assert.Equal(expected.Help, macro.Element("help_text")?.Element("locale_1033")?.Value);
            });
    }

    [Fact]
    public void AStaticToolbarCannotPromiseADynamicCheckMarkOnTheAlternateClick() {
        CommandItem<Macro>.Run alternate = new("Lock", new Macro("Lock", [])) { Marked = new Condition<Option<RhinoDoc>>(static _ => IO.pure(value: true)) };
        CommandItem<Macro>.Run primary = new("Select", new Macro("SelAll", [])) { Alternate = Some(alternate) };
        RuiFile file = new() { Toolbars = [new("Edit", [[primary]])] };

        Expect.FailedReason(RuiDocument.Of(typeof(ToolbarElementsTests).Assembly, file, []), RuiReason.Unsupported);
    }
}
