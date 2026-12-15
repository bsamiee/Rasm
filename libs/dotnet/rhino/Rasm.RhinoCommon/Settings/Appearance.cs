using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandPromptStyle { Links = 0, Graphical = 1, Buttons = 2 }

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class CommandPromptLocation {
    public static readonly CommandPromptLocation SeparatePanel = new(0, nameof(SeparatePanel), CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation SideBar = new(1, nameof(SideBar), CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation CommandHistory = new(2, nameof(CommandHistory), CommandPromptStyle.Links);

    public string Name { get; }

    public CommandPromptStyle Style { get; }
}

public sealed record InterfaceChoices(
    bool Dark, CommandPromptLocation Prompt, CommandPromptStyle Style, bool Autocomplete, bool Fuzzy,
    [property: Range(16, 64)] int ToolbarIcons, [property: Range(16, 64)] int TabIcons, [property: Range(16, 64)] int PanelButtons);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearance {

    // --- [HOST_SETTINGS]

    private const string TabPanelSettings = "Rhino.UI.Internal.TabPanels.TabPanelSettings, Rhino.UI";
    private const string IToolbarSettings = "Rhino.UI.Internal.TabPanels.IToolbarSettings, Rhino.UI";
    private const string ToolbarButtonSettings = "Rhino.UI.Internal.TabPanels.ToolbarButtonSettings, Rhino.UI";
    private const string ToolbarIntSetting = "Rhino.UI.Internal.TabPanels.ToolbarIntSetting, Rhino.UI";
    private const string TabPanelDockSites = "Rhino.UI.Internal.TabPanels.TabPanelDockSites, Rhino.UI";
    private const string RuntimeSettings = "Rhino.UI.Runtime.Settings, Rhino.UI";

    private static object ToolbarButtons => Buttons(Instance(owner: null));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_TabIconSize")]
    private static extern int TabPanelIconSize([UnsafeAccessorType(TabPanelSettings)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "set_TabIconSize")]
    private static extern void TabPanelIconSize([UnsafeAccessorType(TabPanelSettings)] object? owner, int value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_ToolBarImageSize")]
    private static extern int TabPanelToolBarImageSize([UnsafeAccessorType(TabPanelSettings)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "set_ToolBarImageSize")]
    private static extern void TabPanelToolBarImageSize([UnsafeAccessorType(TabPanelSettings)] object? owner, int value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_TabIconSizeChanged([UnsafeAccessorType(TabPanelSettings)] object? owner, EventHandler value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_TabIconSizeChanged([UnsafeAccessorType(TabPanelSettings)] object? owner, EventHandler value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_ToolBarImageSizeChanged([UnsafeAccessorType(TabPanelSettings)] object? owner, EventHandler value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_ToolBarImageSizeChanged([UnsafeAccessorType(TabPanelSettings)] object? owner, EventHandler value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_ItemPadding")]
    private static extern Size ItemPadding([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.Controls.BaseTabControlItem, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "CurrentIconSize")]
    private static extern int OSnapPanelIconSize([UnsafeAccessorType("Rhino.UI.DialogPanels.OSnapPanel, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "CurrentIconSize")]
    private static extern int SelectionFilterUiIconSize([UnsafeAccessorType("Rhino.UI.DialogPanels.SelectionFilterUi, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_Instance")]
    [return: UnsafeAccessorType(IToolbarSettings)]
    private static extern object Instance([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.ToolbarSettings, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Buttons")]
    [return: UnsafeAccessorType(ToolbarButtonSettings)]
    private static extern object Buttons([UnsafeAccessorType(IToolbarSettings)] object settings);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_ButtonSize")]
    private static extern void ButtonSize([UnsafeAccessorType(ToolbarButtonSettings)] object buttons, int value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern int Get([UnsafeAccessorType(ToolbarIntSetting)] object setting);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void Set([UnsafeAccessorType(ToolbarIntSetting)] object setting, int value);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PrivateButtonPadding")]
    [return: UnsafeAccessorType(ToolbarIntSetting)]
    private static extern object PrivateButtonPadding([UnsafeAccessorType(ToolbarButtonSettings)] object buttons);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PrivatePanelButtonSize")]
    [return: UnsafeAccessorType(ToolbarIntSetting)]
    private static extern object PrivatePanelButtonSize([UnsafeAccessorType(ToolbarButtonSettings)] object buttons);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void add_SettingChanged([UnsafeAccessorType(ToolbarButtonSettings)] object buttons, EventHandler<string> value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void remove_SettingChanged([UnsafeAccessorType(ToolbarButtonSettings)] object buttons, EventHandler<string> value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void RefreshIcons([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.OldCodeExtensions, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern double get_TextChangingEventsDelay([UnsafeAccessorType(RuntimeSettings)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern double get_StepEventsDelay([UnsafeAccessorType(RuntimeSettings)] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(TabPanelDockSites)]
    private static extern object? FromDocument([UnsafeAccessorType(TabPanelDockSites)] object? owner, RhinoDoc doc);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_StatusBar")]
    [return: UnsafeAccessorType("Rhino.UI.Internal.TabPanels.Controls.StatusBar, Rhino.UI")]
    private static extern object StatusBar([UnsafeAccessorType(TabPanelDockSites)] object sites);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_ResizerWidth")]
    private static extern int ResizerWidth([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.Controls.DockSiteResizer, Rhino.UI")] object? owner);

    // --- [SECTIONS]

    private static readonly SettingsNode s_general = SettingsNode.Options.Child("General");
    private static readonly SettingsNode s_mouse = SettingsNode.Options.Child("Mouse");
    private static readonly SettingsNode s_modelAid = SettingsNode.Options.Child("ModelAid");
    private static readonly SettingsNode s_smartTrack = SettingsNode.Options.Child("SmartTrack");
    private static readonly SettingsNode s_appearance = SettingsNode.Options.Child("Appearance");
    private static readonly SettingsNode s_graphics = SettingsNode.Options.Child("OpenGL");
    private static readonly SettingsNode s_themes = SettingsNode.Options.Child("Themes");
    private static readonly SettingsNode s_runtime = SettingsNode.Application.Child("UI").Child("Settings");

    private static Preference<Option<T>> Stored<T>(SettingsNode section, [CallerMemberName] string key = "") where T : notnull => Preference.Stored<T>(section, new Key.Named(key));

    // --- [SIGNALS]

    private static readonly HostEvent<Unit> s_tabIconSizeChanged =
        HostEvent.Of<EventHandler, EventArgs>(static handler => add_TabIconSizeChanged(owner: null, handler), static handler => remove_TabIconSizeChanged(owner: null, handler), static react => (_, args) => react(args))
            .Signal;

    private static readonly HostEvent<Unit> s_toolBarImageSizeChanged =
        HostEvent.Of<EventHandler, EventArgs>(static handler => add_ToolBarImageSizeChanged(owner: null, handler), static handler => remove_ToolBarImageSizeChanged(owner: null, handler), static react => (_, args) => react(args))
            .Signal;

    private static readonly HostEvent<Unit> s_buttonsChanged =
        HostEvent.Of<string>(static handler => add_SettingChanged(ToolbarButtons, handler), static handler => remove_SettingChanged(ToolbarButtons, handler)).Signal;

    // --- [MODES]

    public static Preference<bool> DarkMode { get; } =
        Preference.Of(
            IO.lift(static () => HostUtils.RunningInDarkMode),
            static dark => Products.Accepted(() => dark switch {
                true => AppearanceSettings.SetToDarkMode(),
                false => AppearanceSettings.SetToLightMode(),
            }),
            Some(AppSettings.Changed));

    // --- [PROMPT]

    private const string GetPresentationStyle = "Rhino.UI.Internal.DockBars.CommandLine.GetPresentationStyle";
    private const string ModeEntry = "mode";
    private const string StyleKey = "CommandPromptStyle";

    public static Preference<CommandPromptLocation> PromptLocation { get; } =
        Preference.Of(
            new NamedCallback(GetPresentationStyle).Call(
                Thinktecture.Empty.Action<NamedParametersEventArgs>,
                static args => args.TryGetInt(ModeEntry, out int mode) && CommandPromptLocation.TryGet(mode, out CommandPromptLocation? held) ? Some(held) : None),
            static location => CommandMode($"_Location=_{location.Name}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<CommandPromptStyle> PromptStyle { get; } =
        Preference.Of(
            from location in PromptLocation.Read
            from stored in Preference.Stored<CommandPromptStyle>(SettingsNode.Options, new Key.Named(StyleKey)).Read
            select stored.IfNone(location.Style),
            static style => CommandMode($"_Style=_{style}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<bool> AutocompleteCommands { get; } = Preference.Of(s_appearance, new Key.Named(nameof(AutocompleteCommands)), fallback: true);

    public static Preference<bool> FuzzyAutocomplete { get; } = Preference.Of(s_appearance, new Key.Named(nameof(FuzzyAutocomplete)), fallback: true);

    private static IO<Unit> CommandMode(string option) => Products.Accepted(() => RhinoApp.RunScript($"-_CommandMode {option} _Enter", echo: false));

    // --- [GENERAL]

    public static Preference<Option<bool>> MouseOverHighlight { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> MouseOverHighlightSubObjects { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SilhouetteHighlighting { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> ViewportXEdgesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> SelectedObjectCornersShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLineEnabled { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> HiddenLinesShow { get; } = Stored<bool>(s_general);
    public static Preference<Option<bool>> DemoteRealtimeViewsToRenderedOnLoad { get; } = Stored<bool>(s_general);
    public static Preference<Option<int>> ViewportXEdgeThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> ViewportXEdgeStyle { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteMethod { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SilhouetteHighlightOuterScale { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> SelectedObjectCornerThickness { get; } = Stored<int>(s_general);
    public static Preference<Option<int>> HiddenLineMode { get; } = Stored<int>(s_general);
    public static Preference<Option<double>> ViewportXEdgeLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> ViewportXEdgeSensitivity { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SilhouetteHighlightInnerColorScale { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> SelectedObjectCornerLength { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineColorMixingFactor { get; } = Stored<double>(s_general);
    public static Preference<Option<double>> HiddenLineThicknessScale { get; } = Stored<double>(s_general);
    public static Preference<Option<System.Drawing.Color>> SelectedObjectCornerColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<System.Drawing.Color>> HiddenLineColor { get; } = Stored<System.Drawing.Color>(s_general);
    public static Preference<Option<bool>> IncludeDisplayModesInViewMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInViewMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInObjectMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInObjectMenu));
    public static Preference<Option<bool>> IncludeDisplayModesInGripMenu { get; } = Stored<bool>(s_general, "ContextMenu." + nameof(IncludeDisplayModesInGripMenu));

    // --- [MOUSE]

    public static Preference<Option<bool>> TransparentOccluders { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickOccluded { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickingIgnoresGrouping { get; } = Stored<bool>(s_mouse);

    // --- [MODELING_AIDS]

    public static Preference<Option<bool>> ShowOrthoHashMarks { get; } = Stored<bool>(s_modelAid);
    public static Preference<Option<bool>> DominantOrtho { get; } = Stored<bool>(s_modelAid);

    // --- [SMART_TRACK]

    public static Preference<Option<bool>> AutoHideGuides { get; } = Stored<bool>(s_smartTrack);

    // --- [VIEWPORT_APPEARANCE]

    public static Preference<Option<int>> DirectionArrowThickness { get; } = Stored<int>(s_appearance);

    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorU { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorV { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorW { get; } = Stored<System.Drawing.Color>(s_appearance);

    public static Preference<Option<bool>> ShowViewportBorder { get; } = Stored<bool>(s_appearance);

    public static Preference<bool> SurfaceIndicators { get; } =
        Preference.Of(IO.lift(static () => Indicators(None)).OnMainThread, static shown => IO.lift(() => Indicators(Some(shown))).OnMainThread.Map(static _ => unit));

    // --- [GRAPHICS]

    public static Preference<Option<double>> WireThicknessScale { get; } = Stored<double>(s_graphics);
    public static Preference<Option<double>> SkylightShadowResolutionScale { get; } = Stored<double>(s_graphics);

    public static Preference<Option<bool>> AllowGpuProcedurals { get; } = Stored<bool>(s_graphics);
    public static Preference<Option<bool>> QuadBuffering { get; } = Stored<bool>(s_graphics);

    // --- [THEMES]

    public static Preference<Option<int>> ApplicationVisualTheme { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> CommandOptionsPresentationStyle { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> LeftSidebarWidth { get; } = Stored<int>(s_themes);
    public static Preference<Option<int>> RightSidebarWidth { get; } = Stored<int>(s_themes);

    public static Preference<Option<bool>> UseVibrancy { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> LeftSidebarIsOpen { get; } = Stored<bool>(s_themes);
    public static Preference<Option<bool>> RightSidebarIsOpen { get; } = Stored<bool>(s_themes);

    public static Preference<Option<string>> InspectorSidebarSections { get; } = Stored<string>(s_themes);

    // --- [EDIT_DELAYS]

    public static Preference<NodaTime.Duration> TextChangingDelay { get; } =
        Delay(Products.Scoped(static () => get_TextChangingEventsDelay(owner: null)), "TextChangingEventsDelay");

    public static Preference<NodaTime.Duration> StepDelay { get; } =
        Delay(Products.Scoped(static () => get_StepEventsDelay(owner: null)), "StepEventsDelay");

    private static Preference<NodaTime.Duration> Delay(IO<double> seconds, string key)
        => Preference.Of(
            seconds.Map(NodaTime.Duration.FromSeconds),
            delay => Preference.Stored<double>(s_runtime, new Key.Named(key)).Write(Some(delay.TotalSeconds)),
            Some(s_runtime.Saved));

    // --- [ICONS]

    public static Preference<int> TabIconSize { get; } =
        Preference.Of(
            Products.Scoped(static () => TabPanelIconSize(owner: null)),
            static size => Products.Scoped(() => TabPanelIconSize(owner: null, size)),
            Some(s_tabIconSizeChanged));

    public static Preference<int> ToolBarImageSize { get; } =
        Preference.Of(
            Products.Scoped(static () => TabPanelToolBarImageSize(owner: null)),
            static size => Products.Scoped(() => TabPanelToolBarImageSize(owner: null, size))
                >> Products.Scoped(() => ButtonSize(ToolbarButtons, size))
                >> Products.Scoped(static () => RefreshIcons(owner: null)),
            Some(s_toolBarImageSizeChanged));

    public static Preference<int> ButtonPadding { get; } = Toolbar(static () => PrivateButtonPadding(ToolbarButtons));

    public static Preference<int> PanelButtonSize { get; } = Toolbar(static () => PrivatePanelButtonSize(ToolbarButtons));

    public static Preference<int> OSnapIconSize { get; } = Strip(nameof(OSnapIconSize), Products.Scoped(static () => OSnapPanelIconSize(owner: null)));

    public static Preference<int> SelectionFilterIconSize { get; } = Strip(nameof(SelectionFilterIconSize), Products.Scoped(static () => SelectionFilterUiIconSize(owner: null)));

    private static Preference<int> Toolbar(Func<object> setting)
        => Preference.Of(
            Products.Scoped(() => Get(setting())),
            size => Products.Scoped(() => Set(setting(), size)),
            Some(s_buttonsChanged));

    private static Preference<int> Strip(string key, IO<int> current)
        => Preference.Of(current, size => Preference.Stored<int>(SettingsNode.Application, new Key.Named(key)).Write(Some(size)), Some(SettingsNode.Application.Saved));

    // --- [DENSITY]

    public static IO<IO<Unit>> IconSizes(int stripHeight, int glyph, int row)
        => from even in IO.lift(() => Fault.Unless(int.IsEvenInteger(row - glyph), RhinoReason.OutOfRange, (row, glyph)))
           from inset in Products.Scoped(static () => ItemPadding(owner: null).Height)
           let tab = stripHeight - 2 * inset
           from restore in Preference.Swap(
               ButtonPadding.Swap((row - glyph) / 2), ToolBarImageSize.Swap(glyph), TabIconSize.Swap(tab), PanelButtonSize.Swap(tab), OSnapIconSize.Swap(tab), SelectionFilterIconSize.Swap(tab))
           select restore;

    public static IO<int> HistoryBand(RhinoDoc doc, Option<int> promptRow, int stack)
        => from settings in IO.lift(AppearanceSettings.GetCurrentState)
           from pitch in (from font in use(() => new Font(settings.CommandPromptFontName, settings.CommandPromptFontSize / 10f)) select (int)font.LineHeight).Bracket()
           from sites in Products.Scoped(() => Conversions.Required(FromDocument(owner: null, doc))).Bind(static found => IO.lift(found))
           from chrome in Products.Scoped(() => ((Control)StatusBar(sites)).Height + ResizerWidth(owner: null))
           let addend = promptRow.Match(Some: static at => at + 1, None: static () => 0)
           select (stack - chrome - addend) / pitch * pitch + addend;

    // --- [INDICATORS]

    private static unsafe Fin<bool> Indicators(Option<bool> shown)
        => shown.Match(
            Some: value => Native.Value<bool>(nameof(SurfaceIndicators), prior => Shown(value, prior)),
            None: static () => Native.Value<bool>(nameof(SurfaceIndicators), static prior => HostNative.rasm_rhino_surface_indicators_set(null, prior)));

    private static unsafe rasm_rhino_status Shown(bool shown, bool* prior) => HostNative.rasm_rhino_surface_indicators_set(&shown, prior);

    // --- [CHOICES]

    public static StateSource<InterfaceChoices> Choices { get; } =
        StateSource.Join(
            StateSource.Join(
                DarkMode.State, PromptLocation.State, PromptStyle.State, AutocompleteCommands.State,
                static (dark, prompt, style, autocomplete) => (Dark: dark, Prompt: prompt, Style: style, Autocomplete: autocomplete),
                static parts => (parts.Dark, parts.Prompt, parts.Style, parts.Autocomplete)),
            StateSource.Join(
                FuzzyAutocomplete.State, ToolBarImageSize.State, TabIconSize.State, PanelButtonSize.State,
                static (fuzzy, toolbar, tab, panel) => (Fuzzy: fuzzy, Toolbar: toolbar, Tab: tab, Panel: panel),
                static parts => (parts.Fuzzy, parts.Toolbar, parts.Tab, parts.Panel)),
            static (first, second) => new InterfaceChoices(first.Dark, first.Prompt, first.Style, first.Autocomplete, second.Fuzzy, second.Toolbar, second.Tab, second.Panel),
            static choices => (
                (Dark: choices.Dark, Prompt: choices.Prompt, Style: choices.Style, Autocomplete: choices.Autocomplete),
                (Fuzzy: choices.Fuzzy, Toolbar: choices.ToolbarIcons, Tab: choices.TabIcons, Panel: choices.PanelButtons)));
}
