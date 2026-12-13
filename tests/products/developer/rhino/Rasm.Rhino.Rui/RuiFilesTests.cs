using System.Reflection;
using System.Runtime.InteropServices;
using System.Xml.Linq;
using Eto.Drawing;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Testing;

[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Guid("9e6b2d40-7a1c-4c32-8c5a-2b3f4e5d6a7b")]

namespace Rasm.Rhino.Rui.Tests;

// --- [MODELS] --------------------------------------------------------------------------

public abstract class FixturePlugIn : IDefined<PlugInDefinition> {
    private static readonly Command<Macro>.Run s_run = new(
        new CommandAppearance("SampleRun", "Sample Run") {
            Help = Some("Run the sample command"),
            Icon = Some(new IconResource(typeof(IconResource).Assembly, "presets.svg")),
        },
        new Macro("SampleCommand", []));

    private static readonly ToolbarRow s_bar = new(new CommandAppearance("SampleBar", "Sample Bar"), [[s_run]]);

    static PlugInDefinition IDefined<PlugInDefinition>.Definition { get; } = new() {
        Toolbars = Some(new RuiFile {
            Toolbars = [s_bar],
            Groups = [new ToolbarGroupRow(new CommandAppearance("SampleGroup", "Sample Group"), IterableNE.create(new ToolbarTab(s_bar)))],
        }),
    };
}

public sealed class DerivedFixturePlugIn : FixturePlugIn {
    public static PlugInDefinition Definition { get; } = new();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RuiFilesTests(Fixtures fixtures) {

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

        IconResource icon = new(typeof(IconResource).Assembly, "presets.svg");
        Command<Macro>.Run alternate = new(new CommandAppearance("AltCmd", "Alternate"), new Macro("AltCommand", []));
        Command<Macro>.Run primary = new(
            new CommandAppearance("PrimaryCmd", "Primary Action") {
                Help = Some("Help text"),
                Icon = Some(icon),
                Display = Some(ButtonDisplay.IconAndText),
            },
            new Macro("PrimaryCommand", [new ScriptStep.Literal(new ScriptValue.Named("All"))])) { Alternate = Some(alternate) };
        Command<Macro>.Run choiceA = new(new CommandAppearance("ChoiceA", "Choice A") { Platforms = RuiPlatforms.Windows }, new Macro("CmdA", []));
        Command<Macro>.Run choiceB = new(new CommandAppearance("ChoiceB", "Choice B"), new Macro("CmdB", []));
        Command<Macro>.Choice flyoutChoice = new(new CommandAppearance("FlyoutChoice", "Choices"), [choiceA, choiceB]);
        Command<Macro>.Menu subMenu = new(new CommandAppearance("FlyoutMenu", "More"), [[choiceB]]) { Primary = Some(choiceB) };

        ToolbarRow mainBar = new(new CommandAppearance("MainBar", "Main Bar") { Display = Some(ButtonDisplay.Icon) }, [[primary], [flyoutChoice, subMenu]]);
        ToolbarRow sideBar = new(new CommandAppearance("SideBar", "Side Bar"), [[choiceB]]);
        ToolbarRow detailBar = new(new CommandAppearance("DetailBar", "Details"), [[choiceB]]);
        ToolbarGroupRow detailGroup = new(new CommandAppearance("DetailGroup", "Detail Group"), IterableNE.create(new ToolbarTab(detailBar)));
        ToolbarGroupRow sideGroup = new(new CommandAppearance("SideGroup", "Side Group") { Platforms = RuiPlatforms.Mac },
            IterableNE.create(new ToolbarTab(sideBar) { Sidebar = Some(detailGroup) }));
        ToolbarGroupRow mainGroup = new(new CommandAppearance("MainGroup", "Main Group"), IterableNE.create(new ToolbarTab(mainBar) { Sidebar = Some(sideGroup) })) {
            Placement = new ToolbarPlacement.Floating(ToolbarSide.Left, Some(new Rectangle(12, 24, 300, 120))),
            HideSingleTab = true,
            Selected = Some(mainBar),
        };
        ToolbarGroupRow reusedGroup = new(new CommandAppearance("ReusedGroup", "Reused Group"), IterableNE.create(new ToolbarTab(mainBar)));
        MenuExtension extension = MenuExtension.Of(["Tools", "Sample"], [[choiceA], [choiceB]])
            .ThrowIfFail() with { Platforms = RuiPlatforms.Mac };

        RuiFile declared = new() {
            Toolbars = [mainBar],
            Groups = [mainGroup, reusedGroup],
            Extensions = [extension],
            Menus = [subMenu],
        };

        XDocument first = RuiFiles.Document(assembly, declared, []).ThrowIfFail();
        XDocument second = RuiFiles.Document(assembly, declared, []).ThrowIfFail();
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
        Assert.All(items[2..4], static item => Assert.Equal("float_to_top", item.Element("link")?.Attribute("style")?.Value));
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
        Assert.Equal("Hilfetext", primaryMacro.Element("help_text")?.Element("locale_1031")?.Value);

        XElement iconXml = Assert.Single(root.Element("icons")?.Elements("icon") ?? []);
        Assert.Equal("presets.svg", iconXml.Attribute("name")?.Value);
        Assert.Equal(iconXml.Attribute("guid")?.Value, primaryMacro.Attribute("bitmap_id")?.Value);
        Assert.Equal("svg", iconXml.Element("light")?.Elements().Single().Name.LocalName);
        Assert.All(items[2..], item => Assert.Contains(root.Element("tool_bars")?.Elements("tool_bar") ?? [], bar => string.Equals(bar.Attribute("guid")?.Value, item.Element("link")?.Value, StringComparison.Ordinal)));
    }

    [Fact]
    public void DocumentRefusesDynamicEnabledOrMarkedToolbarCommandsAsUnsupported() {
        Assembly assembly = typeof(FixturePlugIn).Assembly;
        RowRule rule = new(static _ => IO.pure(value: true));

        Command<Macro>.Run enabledRun = new(new CommandAppearance("EnabledCmd", "Enabled"), new Macro("Cmd", [])) { Enabled = Some(rule) };
        Command<Macro>.Run markedRun = new(new CommandAppearance("MarkedCmd", "Marked"), new Macro("Cmd", [])) { Marked = Some(rule) };
        Command<Macro>.Run alternateMarked = new(new CommandAppearance("OuterCmd", "Outer"), new Macro("Cmd", [])) { Alternate = Some(markedRun) };

        _ = Expect.FailedReason(RuiFiles.Document(assembly, new RuiFile { Toolbars = [new(new CommandAppearance("Bar1", "Bar"), [[enabledRun]])] }, []), RuiReason.Unsupported);
        _ = Expect.FailedReason(RuiFiles.Document(assembly, new RuiFile { Toolbars = [new(new CommandAppearance("Bar2", "Bar"), [[markedRun]])] }, []), RuiReason.Unsupported);
        _ = Expect.FailedReason(RuiFiles.Document(assembly, new RuiFile { Toolbars = [new(new CommandAppearance("Bar3", "Bar"), [[alternateMarked]])] }, []), RuiReason.Unsupported);
    }

    [Fact]
    public void DocumentRefusesConflictingDuplicateGuidsAndMissingIcons() {
        Assembly assembly = typeof(FixturePlugIn).Assembly;
        Command<Macro>.Run run = new(new CommandAppearance("Cmd", "Cmd"), new Macro("Cmd", []));

        RuiFile duplicateBars = new() {
            Toolbars = [
                new(new CommandAppearance("SameKey", "Caption One"), [[run]]),
                new(new CommandAppearance("SameKey", "Caption Two"), [[run]]),
            ],
        };
        _ = Expect.FailedReason(RuiFiles.Document(assembly, duplicateBars, []), RuiReason.Repeated);

        Command<Macro>.Run missingIconRun = new(
            new CommandAppearance("BadIcon", "Bad Icon") { Icon = Some(new IconResource(typeof(IconResource).Assembly, "does_not_exist.svg")) },
            new Macro("Cmd", []));
        _ = Expect.FailedReason(RuiFiles.Document(assembly, new RuiFile { Toolbars = [new(new CommandAppearance("Bar", "Bar"), [[missingIconRun]])] }, []), RuiReason.Missing);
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

        Fin<Unit> result = await RuiFiles.Write(typeof(Fixtures).Assembly.Location, ruiPath).RunSafeAsync(EnvIO.New(token: TestContext.Current.CancellationToken));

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
