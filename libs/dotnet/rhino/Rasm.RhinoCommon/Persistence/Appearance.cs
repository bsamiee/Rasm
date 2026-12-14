using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandPromptStyle { Links = 0, Graphical = 1, Buttons = 2 }

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class CommandPromptLocation {
    public static readonly CommandPromptLocation SeparatePanel = new(0, "SeparatePanel", CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation SideBar = new(1, "SideBar", CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation CommandHistory = new(2, "CommandHistory", CommandPromptStyle.Links);

    public string Name { get; }

    public CommandPromptStyle Style { get; }
}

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

    private static Preference<Option<T>> Stored<T>(SettingsNode section, [CallerMemberName] string key = "") where T : notnull => Preference.Stored<T>(section, key);

    // --- [SIGNALS]

    private static readonly HostEvent<Unit> s_tabIconSizeChanged =
        Subscriptions.On<EventHandler, EventArgs>(static h => add_TabIconSizeChanged(owner: null, h), static h => remove_TabIconSizeChanged(owner: null, h), static handler => handler.Invoke)
            .Signal;

    private static readonly HostEvent<Unit> s_toolBarImageSizeChanged =
        Subscriptions.On<EventHandler, EventArgs>(static h => add_ToolBarImageSizeChanged(owner: null, h), static h => remove_ToolBarImageSizeChanged(owner: null, h), static handler => handler.Invoke)
            .Signal;

    private static readonly HostEvent<Unit> s_buttonsChanged =
        Subscriptions.On<string>(static h => add_SettingChanged(ToolbarButtons, h), static h => remove_SettingChanged(ToolbarButtons, h))
            .Signal;

    // --- [MODES]

    public static Preference<bool> DarkMode { get; } =
        Preference.Of(
            IO.lift(static () => HostUtils.RunningInDarkMode),
            static dark => Products.Accepted(() => dark ? AppearanceSettings.SetToDarkMode() : AppearanceSettings.SetToLightMode()),
            Some(Preference.AppSettingsChanged));

    // --- [PROMPT]

    private const string GetPresentationStyle = "Rhino.UI.Internal.DockBars.CommandLine.GetPresentationStyle";
    private const string ModeEntry = "mode";
    private const string StyleKey = "CommandPromptStyle";

    public static Preference<CommandPromptLocation> PromptLocation { get; } =
        Preference.Of(
            NamedCallbacks.Execute(GetPresentationStyle, static args => args.TryGetInt(ModeEntry, out int mode) && CommandPromptLocation.TryGet(mode, out CommandPromptLocation? held) ? Some(held) : None),
            static location => CommandMode($"_Location=_{location.Name}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<CommandPromptStyle> PromptStyle { get; } =
        Preference.Of(
            from location in PromptLocation.Read
            from found in SettingsNode.Options.Existing
            select found.Bind(static node => Conversions.Present(node.TryGetEnumValue(StyleKey, out CommandPromptStyle held), held)).IfNone(location.Style),
            static style => CommandMode($"_Style=_{style}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<bool> AutocompleteCommands { get; } = Preference.Setting(s_appearance, "AutocompleteCommands", fallback: true);

    public static Preference<bool> FuzzyAutocomplete { get; } = Preference.Setting(s_appearance, "FuzzyAutocomplete", fallback: true);

    private static IO<Unit> CommandMode(string option)
        => Products.Accepted(() => RhinoApp.RunScript($"-_CommandMode {option} _Enter", echo: false));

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
    public static Preference<Option<bool>> DragStartsWindowSelection { get; } = Stored<bool>(s_mouse);
    public static Preference<Option<bool>> PickingIgnoresGrouping { get; } = Stored<bool>(s_mouse);

    // --- [MODELING_AIDS]

    public static Preference<Option<bool>> ShowOrthoHashMarks { get; } = Stored<bool>(s_modelAid);
    public static Preference<Option<bool>> DominantOrtho { get; } = Stored<bool>(s_modelAid);
    public static Preference<Option<bool>> OrthoUseZ { get; } = Stored<bool>(s_modelAid);

    // --- [SMART_TRACK]

    public static Preference<Option<bool>> AutoHideGuides { get; } = Stored<bool>(s_smartTrack);

    // --- [VIEWPORT_APPEARANCE]

    public static Preference<Option<int>> DirectionArrowThickness { get; } = Stored<int>(s_appearance);

    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorU { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorV { get; } = Stored<System.Drawing.Color>(s_appearance);
    public static Preference<Option<System.Drawing.Color>> DirectionArrowColorW { get; } = Stored<System.Drawing.Color>(s_appearance);

    public static Preference<Option<bool>> ShowViewportBorder { get; } = Stored<bool>(s_appearance);
    public static Preference<Option<bool>> ShowLayoutDropShadow { get; } = Stored<bool>(s_appearance);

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

    private static readonly SettingsNode s_runtime = SettingsNode.Application.Child("UI").Child("Settings");

    public static Preference<NodaTime.Duration> TextChangingDelay { get; } =
        Delay(Products.Scoped(static () => get_TextChangingEventsDelay(owner: null)), "TextChangingEventsDelay");

    public static Preference<NodaTime.Duration> StepDelay { get; } =
        Delay(Products.Scoped(static () => get_StepEventsDelay(owner: null)), "StepEventsDelay");

    private static Preference<NodaTime.Duration> Delay(IO<double> seconds, string key)
        => Preference.Of(
            seconds.Map(NodaTime.Duration.FromSeconds),
            delay => s_runtime.Created.Bind(node => IO.lift(() => node.SetDouble(key, delay.TotalSeconds))),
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

    public static Preference<int> OSnapIconSize { get; } = Strip("OSnapIconSize", Products.Scoped(static () => OSnapPanelIconSize(owner: null)));

    public static Preference<int> SelectionFilterIconSize { get; } = Strip("SelectionFilterIconSize", Products.Scoped(static () => SelectionFilterUiIconSize(owner: null)));

    private static Preference<int> Toolbar(Func<object> setting)
        => Preference.Of(
            Products.Scoped(() => Get(setting())),
            size => Products.Scoped(() => Set(setting(), size)),
            Some(s_buttonsChanged));

    private static Preference<int> Strip(string key, IO<int> current)
        => Preference.Of(
            current,
            size =>
                from node in SettingsNode.Application.Created
                from written in IO.lift(() => node.SetInteger(key, size))
                from flushed in IO.lift(static () => PlugIn.FlushSettingsSavedQueue())
                select unit,
            Some(SettingsNode.Application.Saved));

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
}
