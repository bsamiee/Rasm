using System.ComponentModel;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Xml.Linq;
using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Testing;
using Rasm.UI.Editing.Properties;

[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Guid("9e6b2d40-7a1c-4c32-8c5a-2b3f4e5d6a7b")]

namespace Rasm.Rhino.Rui.Tests;

// --- [MODELS] --------------------------------------------------------------------------

public abstract class FixturePlugIn : IDefined<PlugInDefinition> {
    private static readonly CommandItem<Macro>.Run s_run = new(
        new Presentation("SampleRun") {
            Caption = "Sample Run",
            Help = Some("Run the sample command"),
            Icon = Some<IconResource>(new IconResource.Embedded(typeof(IconResource).Assembly, "presets.svg")),
        },
        new Macro("SampleCommand", []));

    private static readonly ToolbarDefinition s_bar = new(new Presentation("SampleBar") { Caption = "Sample Bar" }, [[s_run]]);

    static PlugInDefinition IDefined<PlugInDefinition>.Definition { get; } = new() {
        Toolbars = Some(new RuiFile {
            Toolbars = [s_bar],
            Containers = [new ToolbarContainer(new Presentation("SampleGroup") { Caption = "Sample Group" }, IterableNE.create(new ToolbarTab(s_bar)))],
        }),
    };
}

public sealed class DerivedFixturePlugIn : FixturePlugIn {
    public static PlugInDefinition Definition { get; } = new();
}

public sealed record Placement(DayOfWeek Day, [property: Description("from the middle")] bool Centered);

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RuiDocumentTests(Fixtures fixtures) {

    // --- [TRANSLATIONS]

    [Theory]
    [InlineData("Open", "Öffnen", null)]
    [InlineData("Close", "Schließen", null)]
    [InlineData("Export", "Exportieren", "Exporter")]
    [InlineData("Untranslated", null, null)]
    public void TranslationsMergeLocalesAndPreferExactEnglishOverContextFallback(string english, string? german, string? french) {
        Translations translations = Translations.Read(typeof(FixturePlugIn).Assembly);
        XElement text = translations.Of("text", english);

        Assert.Equal(english, Assert.Single(text.Elements("locale_1033")).Value);
        Assert.Equal(german, text.Element("locale_1031")?.Value);
        Assert.Equal(french, text.Element("locale_1036")?.Value);
    }

    // --- [DOCUMENT_XML]

    [Fact]
    public void DocumentEmitsRhinoV5XmlWithDeterministicIdsFlyoutsSpacersMenusAndPlatformInheritance() {
        Assembly assembly = typeof(FixturePlugIn).Assembly;
        Guid plugInId = Guid.Parse(Assert.IsType<GuidAttribute>(assembly.GetCustomAttribute<GuidAttribute>()).Value);

        IconResource icon = new IconResource.Embedded(typeof(IconResource).Assembly, "presets.svg");
        CommandItem<Macro>.Run alternate = new(new Presentation("AltCmd") { Caption = "Alternate" }, new Macro("AltCommand", []));
        CommandItem<Macro>.Run primary = new(
            new Presentation("PrimaryCmd") {
                Caption = "Primary Action",
                Help = Some("Help text"),
                Icon = Some(icon),
                Display = Some(ButtonDisplay.IconAndText),
            },
            new Macro("PrimaryCommand", [new MacroStep.Literal(new ScriptValue.Named("All"))])) { Alternate = Some(alternate) };
        CommandItem<Macro>.Run choiceA = new(new Presentation("ChoiceA") { Caption = "Choice A", Platforms = HostPlatforms.Windows }, new Macro("CmdA", []));
        CommandItem<Macro>.Run choiceB = new(new Presentation("ChoiceB") { Caption = "Choice B" }, new Macro("CmdB", []));
        CommandItem<Macro>.Choice flyoutChoice = new(new Presentation("FlyoutChoice") { Caption = "Choices" }, [choiceA, choiceB]);
        CommandItem<Macro>.Menu subMenu = new(new Presentation("FlyoutMenu") { Caption = "More" }, [[choiceB]]) { Primary = Some(choiceB) };

        ToolbarDefinition mainBar = new(new Presentation("MainBar") { Caption = "Main Bar", Display = Some(ButtonDisplay.Icon) }, [[primary], [flyoutChoice, subMenu]]);
        ToolbarDefinition sideBar = new(new Presentation("SideBar") { Caption = "Side Bar" }, [[choiceB]]);
        ToolbarDefinition detailBar = new(new Presentation("DetailBar") { Caption = "Details" }, [[choiceB]]);
        ToolbarContainer detailGroup = new(new Presentation("DetailGroup") { Caption = "Detail Group" }, IterableNE.create(new ToolbarTab(detailBar)));
        ToolbarContainer sideGroup = new(new Presentation("SideGroup") { Caption = "Side Group", Platforms = HostPlatforms.Mac },
            IterableNE.create(new ToolbarTab(sideBar) { Sidebar = Some(detailGroup) }));
        ToolbarContainer mainGroup = new(new Presentation("MainGroup") { Caption = "Main Group" }, IterableNE.create(new ToolbarTab(mainBar) { Sidebar = Some(sideGroup) })) {
            Placement = new ToolbarPlacement.Floating(DockSide.Left) { Bounds = Some(new Rectangle(12, 24, 300, 120)) },
            HidesSingleTab = true,
            Selected = Some(mainBar),
        };
        ToolbarContainer reusedGroup = new(new Presentation("ReusedGroup") { Caption = "Reused Group" }, IterableNE.create(new ToolbarTab(mainBar)));
        MenuExtension extension = MenuExtension.Of(["Tools", "Sample"], [[choiceA], [choiceB]])
            .ThrowIfFail() with { Platforms = HostPlatforms.Mac };

        RuiFile declared = new() {
            Toolbars = [mainBar],
            Containers = [mainGroup, reusedGroup],
            Extensions = [extension],
            Menus = [subMenu],
        };

        XDocument first = RuiDocument.Of(assembly, declared, []).ThrowIfFail();
        XDocument second = RuiDocument.Of(assembly, declared, []).ThrowIfFail();
        Assert.True(XNode.DeepEquals(first, second));

        XElement root = Assert.IsType<XElement>(first.Root);
        Assert.Equal("RhinoUI", root.Name.LocalName);
        Assert.Equal("5", root.Attribute("major_ver")?.Value);
        Assert.Equal("0", root.Attribute("minor_ver")?.Value);
        Assert.Equal(plugInId.ToString("D"), root.Attribute("guid")?.Value);
        Assert.Equal(plugInId.ToString("D"), root.Attribute("plug_in_guid")?.Value);

        const string ExpectedBarId = "2b13b34c-b1c7-5564-ac52-e9b3b2fbca3e";
        XElement mainBarXml = Assert.Single(root.Element("tool_bars")?.Elements("tool_bar") ?? [], static e => string.Equals(e.Attribute("guid")?.Value, ExpectedBarId, StringComparison.Ordinal));
        XElement[] items = [.. mainBarXml.Elements("tool_bar_item")];
        Assert.Equal(5, items.Length);
        Assert.Equal("spacer", items[1].Attribute("button_style")?.Value);
        Assert.All(items[2..4], static item => Assert.Equal("floattotop", item.Element("link")?.Attribute("style")?.Value));
        Assert.Equal(items[2].Element("link")?.Value, items[3].Element("link")?.Value);
        Assert.Equal("normal", items[4].Element("link")?.Attribute("style")?.Value);

        XElement mainGroupXml = Assert.Single(root.Element("tool_bar_groups")?.Elements("tool_bar_group") ?? [], static e => e.Element("text")?.Element("locale_1033")?.Value is "Main Group");
        Assert.Equal("true", mainGroupXml.Attribute("hide_single_tab")?.Value);
        XElement mainTabXml = Assert.Single(mainGroupXml.Elements("tool_bar_group_item"));
        Assert.Equal(mainTabXml.Attribute("guid")?.Value, mainGroupXml.Attribute("active_tool_bar_group")?.Value);
        Assert.Equal(ExpectedBarId, mainTabXml.Element("tool_bar_id")?.Value);
        XElement sideGroupXml = Assert.Single(root.Element("tool_bar_groups")?.Elements("tool_bar_group") ?? [], static e => e.Element("text")?.Element("locale_1033")?.Value is "Side Group");
        Assert.Equal(sideGroupXml.Attribute("guid")?.Value, mainTabXml.Element("sidebar")?.Value);
        XElement sideTabXml = Assert.Single(sideGroupXml.Elements("tool_bar_group_item"));
        XElement detailGroupXml = Assert.Single(root.Element("tool_bar_groups")?.Elements("tool_bar_group") ?? [], static e => e.Element("text")?.Element("locale_1033")?.Value is "Detail Group");
        Assert.Equal(detailGroupXml.Attribute("guid")?.Value, sideTabXml.Element("sidebar")?.Value);
        Assert.All(Seq(sideTabXml, Assert.Single(detailGroupXml.Elements("tool_bar_group_item"))), tab => {
            Guid barId = (Guid)Assert.IsType<XElement>(tab.Element("tool_bar_id"));
            XElement barXml = Assert.Single(root.Element("tool_bars")?.Elements("tool_bar") ?? [], bar => (Guid?)bar.Attribute("guid") == barId);
            Assert.Equal("Mac", barXml.Attribute("platforms")?.Value);
        });
        XElement reusedGroupXml = Assert.Single(root.Element("tool_bar_groups")?.Elements("tool_bar_group") ?? [], static e => e.Element("text")?.Element("locale_1033")?.Value is "Reused Group");
        Guid reusedBarId = (Guid)Assert.IsType<XElement>(Assert.Single(reusedGroupXml.Elements("tool_bar_group_item")).Element("tool_bar_id"));
        Assert.NotEqual((Guid?)mainTabXml.Element("tool_bar_id"), reusedBarId);
        XElement reusedBarXml = Assert.Single(root.Element("tool_bars")?.Elements("tool_bar") ?? [], bar => (Guid?)bar.Attribute("guid") == reusedBarId);
        Assert.Equal(items.Select(static item => (Guid?)item.Element("left_macro_id")), reusedBarXml.Elements("tool_bar_item").Select(static item => (Guid?)item.Element("left_macro_id")));
        XElement dockInfo = Assert.IsType<XElement>(mainGroupXml.Element("dock_bar_info"));
        Assert.Equal("true", dockInfo.Attribute("floating")?.Value);
        Assert.Equal("12,24", dockInfo.Attribute("float_point")?.Value);
        Assert.Equal("300,120", dockInfo.Attribute("float_size")?.Value);
        Assert.Single(root.Element("menus")?.Elements("menu") ?? []);

        XElement extendedItem = Assert.Single(root.Element("extend_rhino_menus")?.Descendants("menu_item") ?? []);
        Assert.Equal("Mac", extendedItem.Attribute("platforms")?.Value);
        Assert.Equal("Tools::Sample", extendedItem.Attribute("ExtendRhinoMenu")?.Value);
        Assert.Equal("Choice B", extendedItem.Element("text")?.Element("locale_1033")?.Value);

        XElement[] macros = [.. root.Element("macros")?.Elements("macro_item") ?? []];
        XElement primaryMacro = Assert.Single(macros, static m => m.Element("text")?.Element("locale_1033")?.Value is "Primary Action");
        XElement alternateMacro = Assert.Single(macros, static m => m.Element("text")?.Element("locale_1033")?.Value is "Alternate");
        Assert.Equal(primaryMacro.Attribute("guid")?.Value, items[0].Element("left_macro_id")?.Value);
        Assert.Equal(alternateMacro.Attribute("guid")?.Value, items[0].Element("right_macro_id")?.Value);
        Assert.All(Seq<(string Platform, string Script)>(("Mac", "! _CmdB"), ("Win", "! _CmdA")), expected => {
            XElement choice = Assert.Single(items[2..4], item => string.Equals(item.Attribute("platforms")?.Value, expected.Platform, StringComparison.Ordinal));
            Guid action = (Guid)Assert.IsType<XElement>(choice.Element("left_macro_id"));
            Assert.Equal(expected.Script, Assert.Single(macros, macro => (Guid?)macro.Attribute("guid") == action).Element("script")?.Value);
        });
        Assert.Equal("! _AltCommand", alternateMacro.Element("script")?.Value);
        Assert.Equal("! _PrimaryCommand _All", primaryMacro.Element("script")?.Value);
        Assert.Equal("Hauptaktion", primaryMacro.Element("text")?.Element("locale_1031")?.Value);
        Assert.Equal("Hilfetext", primaryMacro.Element("tooltip")?.Element("locale_1031")?.Value);

        XElement iconXml = Assert.Single(root.Element("icons")?.Elements("icon") ?? []);
        Assert.Equal("presets.svg", iconXml.Attribute("name")?.Value);
        Assert.Equal(iconXml.Attribute("guid")?.Value, primaryMacro.Attribute("bitmap_id")?.Value);
        Assert.Equal("svg", iconXml.Element("light")?.Elements().Single().Name.LocalName);
        Assert.All(items[2..], item => Assert.Contains(root.Element("tool_bars")?.Elements("tool_bar") ?? [], bar => string.Equals(bar.Attribute("guid")?.Value, item.Element("link")?.Value, StringComparison.Ordinal)));
    }

    [Fact]
    public void EachClickOfAPropertyButtonExplainsWhatItSetsInWordsRhinoReads() {
        CommandDefinition command = new("Place", new CommandInput.Document(static _ => unitIO));
        ToolbarDefinition bar = new(new Presentation("Days"), (PropertyItems.Of(command, Property.Of(static (Placement placement) => placement.Day)) with {
            Stops = [DayOfWeek.Monday],
            Alternate = [Property.Of(static (Placement placement) => placement.Centered).To(value: true)],
            Presented = static day => new Presentation(day.ToString()) { Help = "Monday, at its start" },
        }).Groups);

        XElement root = Assert.IsType<XElement>(RuiDocument.Of(typeof(FixturePlugIn).Assembly, new RuiFile {
            Containers = [new ToolbarContainer(new Presentation("Days"), IterableNE.create(new ToolbarTab(bar) { AsMenu = true }))],
        }, [command]).ThrowIfFail().Root);

        Assert.Equal(
            [("! _Place _Day=_Monday", "Monday, at its start"), ("! _Place _Day=_Monday _Centered=_Yes", "Monday, at its start, from the middle")],
            root.Descendants("macro_item").Select(static macro => (macro.Element("script")?.Value, macro.Element("tooltip")?.Element("locale_1033")?.Value)));
        Assert.All(root.Descendants("macro_item"), static macro => Assert.Equal(macro.Element("tooltip")?.Value, macro.Element("help_text")?.Value));
        Assert.Equal("true", Assert.Single(root.Descendants("tool_bar_group_item")).Attribute("as_menu")?.Value);
    }

    [Fact]
    public void DocumentRefusesDynamicEnabledOrMarkedToolbarCommandsAsUnsupported() {
        Assembly assembly = typeof(FixturePlugIn).Assembly;
        ItemRule rule = new(static _ => IO.pure(value: true));

        CommandItem<Macro>.Run enabledRun = new(new Presentation("EnabledCmd") { Caption = "Enabled" }, new Macro("Cmd", [])) { Enabled = Some(rule) };
        CommandItem<Macro>.Run markedRun = new(new Presentation("MarkedCmd") { Caption = "Marked" }, new Macro("Cmd", [])) { Marked = Some(rule) };
        CommandItem<Macro>.Run alternateMarked = new(new Presentation("OuterCmd") { Caption = "Outer" }, new Macro("Cmd", [])) { Alternate = Some(markedRun) };

        _ = Expect.FailedReason(RuiDocument.Of(assembly, new RuiFile { Toolbars = [new(new Presentation("Bar1") { Caption = "Bar" }, [[enabledRun]])] }, []), RuiReason.Unsupported);
        _ = Expect.FailedReason(RuiDocument.Of(assembly, new RuiFile { Toolbars = [new(new Presentation("Bar2") { Caption = "Bar" }, [[markedRun]])] }, []), RuiReason.Unsupported);
        _ = Expect.FailedReason(RuiDocument.Of(assembly, new RuiFile { Toolbars = [new(new Presentation("Bar3") { Caption = "Bar" }, [[alternateMarked]])] }, []), RuiReason.Unsupported);
    }

    [Fact]
    public void DocumentRefusesConflictingDuplicateGuidsAndMissingIcons() {
        Assembly assembly = typeof(FixturePlugIn).Assembly;
        CommandItem<Macro>.Run run = new(new Presentation("Cmd"), new Macro("Cmd", []));

        RuiFile duplicateBars = new() {
            Toolbars = [
                new(new Presentation("SameKey") { Caption = "Caption One" }, [[run]]),
                new(new Presentation("SameKey") { Caption = "Caption Two" }, [[run]]),
            ],
        };
        _ = Expect.FailedReason(RuiDocument.Of(assembly, duplicateBars, []), RuiReason.Repeated);

        CommandItem<Macro>.Run missingIconRun = new(
            new Presentation("BadIcon") { Caption = "Bad Icon", Icon = Some<IconResource>(new IconResource.Embedded(typeof(IconResource).Assembly, "does_not_exist.svg")) },
            new Macro("Cmd", []));
        _ = Expect.FailedReason(RuiDocument.Of(assembly, new RuiFile { Toolbars = [new(new Presentation("Bar"), [[missingIconRun]])] }, []), RuiReason.Missing);
    }

    // --- [FILES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ToolbarlessPlugInDeletesOnlyExistingRui(bool parentExists) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string parent = parentExists ? folder.FullName : Path.Combine(folder.FullName, "nonexistent", "nested");
        string ruiPath = Path.Combine(parent, "toolbarless.rui");
        await (parentExists ? File.WriteAllTextAsync(ruiPath, "<RhinoUI />", TestContext.Current.CancellationToken) : Task.CompletedTask);

        Fin<Unit> result = await RuiDocument.Write(FilePath.From(typeof(Fixtures).Assembly.Location).ThrowIfFail(), FilePath.From(ruiPath).ThrowIfFail())
            .RunSafeAsync(EnvIO.New(token: TestContext.Current.CancellationToken));

        Assert.True(result.IsSucc, result.ToString());
        Assert.False(File.Exists(ruiPath));
        Assert.Equal(parentExists, Directory.Exists(parent));
    }

    [Fact]
    public async Task WriterUsesTheStaticInterfaceDefinitionAcrossInheritedHandlersAndRejectsMalformedArguments() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string ruiPath = Path.Combine(folder.FullName, "sample.rui");
        string refsPath = Path.Combine(folder.FullName, "sample.rui.references");
        await File.WriteAllLinesAsync(refsPath, Directory.EnumerateFiles(AppContext.BaseDirectory, "*.dll"), TestContext.Current.CancellationToken);

        int ok = Program.Main([Path.Combine(folder.FullName, "Sample.csproj"), typeof(FixturePlugIn).Assembly.Location, ruiPath, refsPath]);
        Assert.Equal(0, ok);

        XDocument written = XDocument.Load(ruiPath);
        XElement root = Assert.IsType<XElement>(written.Root);
        Assert.Equal("RhinoUI", root.Name.LocalName);
        Assert.Equal(typeof(FixturePlugIn).Assembly.GetCustomAttribute<GuidAttribute>()?.Value, root.Attribute("guid")?.Value);
        Assert.Single(root.Element("tool_bars")?.Elements("tool_bar") ?? [], static bar => bar.Element("text")?.Element("locale_1033")?.Value is "Sample Bar");
        Assert.Single(root.Element("macros")?.Elements("macro_item") ?? [], static macro => macro.Element("text")?.Element("locale_1033")?.Value is "Sample Run");

        int badArgs = Program.Main(["missing-args"]);
        Assert.Equal(1, badArgs);
    }
}
