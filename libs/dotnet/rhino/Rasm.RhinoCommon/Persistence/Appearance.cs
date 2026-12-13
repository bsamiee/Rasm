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
            NamedCallbacks.Execute(GetPresentationStyle, static args => Conversions.Present(args.TryGetInt(ModeEntry, out int mode), mode).Bind(static mode => Optional(CommandPromptLocation.TryGet(mode, out CommandPromptLocation? held) ? held : null))),
            static location => CommandMode($"_Location=_{location.Name}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<CommandPromptStyle> PromptStyle { get; } =
        Preference.Of(
            from location in PromptLocation.Read
            from found in SettingsNode.Options.Existing
            select found.Bind(static node => Conversions.Present(node.TryGetEnumValue(StyleKey, out CommandPromptStyle held), held)).IfNone(location.Style),
            static style => CommandMode($"_Style=_{style}"),
            Some(SettingsNode.Application.Saved));

    public static Preference<bool> AutocompleteCommands { get; } = Preference.Setting(SettingsNode.Options.Child("Appearance"), "AutocompleteCommands", fallback: true);

    public static Preference<bool> FuzzyAutocomplete { get; } = Preference.Setting(SettingsNode.Options.Child("Appearance"), "FuzzyAutocomplete", fallback: true);

    private static IO<Unit> CommandMode(string option)
        => Products.Accepted(() => RhinoApp.RunScript($"-_CommandMode {option} _Enter", echo: false));

    // --- [GENERAL]

    public static ApplicationSetting<bool> MouseOverHighlight { get; } = new("General", nameof(MouseOverHighlight));
    public static ApplicationSetting<bool> MouseOverHighlightSubObjects { get; } = new("General", nameof(MouseOverHighlightSubObjects));
    public static ApplicationSetting<bool> SilhouetteHighlighting { get; } = new("General", nameof(SilhouetteHighlighting));
    public static ApplicationSetting<bool> ViewportXEdgesShow { get; } = new("General", nameof(ViewportXEdgesShow));
    public static ApplicationSetting<bool> SelectedObjectCornersShow { get; } = new("General", nameof(SelectedObjectCornersShow));
    public static ApplicationSetting<bool> HiddenLineEnabled { get; } = new("General", nameof(HiddenLineEnabled));
    public static ApplicationSetting<bool> HiddenLinesShow { get; } = new("General", nameof(HiddenLinesShow));
    public static ApplicationSetting<bool> DemoteRealtimeViewsToRenderedOnLoad { get; } = new("General", nameof(DemoteRealtimeViewsToRenderedOnLoad));
    public static ApplicationSetting<int> ViewportXEdgeThickness { get; } = new("General", nameof(ViewportXEdgeThickness));
    public static ApplicationSetting<int> ViewportXEdgeStyle { get; } = new("General", nameof(ViewportXEdgeStyle));
    public static ApplicationSetting<int> SilhouetteThickness { get; } = new("General", nameof(SilhouetteThickness));
    public static ApplicationSetting<int> SilhouetteMethod { get; } = new("General", nameof(SilhouetteMethod));
    public static ApplicationSetting<int> SilhouetteHighlightOuterScale { get; } = new("General", nameof(SilhouetteHighlightOuterScale));
    public static ApplicationSetting<int> SelectedObjectCornerThickness { get; } = new("General", nameof(SelectedObjectCornerThickness));
    public static ApplicationSetting<int> HiddenLineMode { get; } = new("General", nameof(HiddenLineMode));
    public static ApplicationSetting<double> ViewportXEdgeLength { get; } = new("General", nameof(ViewportXEdgeLength));
    public static ApplicationSetting<double> ViewportXEdgeSensitivity { get; } = new("General", nameof(ViewportXEdgeSensitivity));
    public static ApplicationSetting<double> SilhouetteHighlightInnerFactor { get; } = new("General", nameof(SilhouetteHighlightInnerFactor));
    public static ApplicationSetting<double> SilhouetteHighlightInnerColorScale { get; } = new("General", nameof(SilhouetteHighlightInnerColorScale));
    public static ApplicationSetting<double> SelectedObjectCornerLength { get; } = new("General", nameof(SelectedObjectCornerLength));
    public static ApplicationSetting<double> HiddenLineColorMixingFactor { get; } = new("General", nameof(HiddenLineColorMixingFactor));
    public static ApplicationSetting<double> HiddenLineThicknessScale { get; } = new("General", nameof(HiddenLineThicknessScale));
    public static ApplicationSetting<System.Drawing.Color> SelectedObjectCornerColor { get; } = new("General", nameof(SelectedObjectCornerColor));
    public static ApplicationSetting<System.Drawing.Color> HiddenLineColor { get; } = new("General", nameof(HiddenLineColor));
    public static ApplicationSetting<bool> IncludeDisplayModesInViewMenu { get; } = new("General", "ContextMenu." + nameof(IncludeDisplayModesInViewMenu));
    public static ApplicationSetting<bool> IncludeDisplayModesInObjectMenu { get; } = new("General", "ContextMenu." + nameof(IncludeDisplayModesInObjectMenu));
    public static ApplicationSetting<bool> IncludeDisplayModesInGripMenu { get; } = new("General", "ContextMenu." + nameof(IncludeDisplayModesInGripMenu));

    // --- [MOUSE]

    public static ApplicationSetting<bool> TransparentOccluders { get; } = new("Mouse", nameof(TransparentOccluders));
    public static ApplicationSetting<bool> PickOccluded { get; } = new("Mouse", nameof(PickOccluded));
    public static ApplicationSetting<bool> DragStartsWindowSelection { get; } = new("Mouse", nameof(DragStartsWindowSelection));
    public static ApplicationSetting<bool> PickingIgnoresGrouping { get; } = new("Mouse", nameof(PickingIgnoresGrouping));

    // --- [MODELING_AIDS]

    public static ApplicationSetting<bool> ShowOrthoHashMarks { get; } = new("ModelAid", nameof(ShowOrthoHashMarks));
    public static ApplicationSetting<bool> DominantOrtho { get; } = new("ModelAid", nameof(DominantOrtho));
    public static ApplicationSetting<bool> OrthoUseZ { get; } = new("ModelAid", nameof(OrthoUseZ));

    // --- [SMART_TRACK]

    public static ApplicationSetting<bool> AutoHideGuides { get; } = new("SmartTrack", nameof(AutoHideGuides));

    // --- [VIEWPORT_APPEARANCE]

    public static ApplicationSetting<int> DirectionArrowThickness { get; } = new("Appearance", nameof(DirectionArrowThickness));

    public static ApplicationSetting<System.Drawing.Color> DirectionArrowColorU { get; } = new("Appearance", nameof(DirectionArrowColorU));
    public static ApplicationSetting<System.Drawing.Color> DirectionArrowColorV { get; } = new("Appearance", nameof(DirectionArrowColorV));
    public static ApplicationSetting<System.Drawing.Color> DirectionArrowColorW { get; } = new("Appearance", nameof(DirectionArrowColorW));

    public static ApplicationSetting<bool> ShowViewportBorder { get; } = new("Appearance", nameof(ShowViewportBorder));
    public static ApplicationSetting<bool> ShowLayoutDropShadow { get; } = new("Appearance", nameof(ShowLayoutDropShadow));

    // --- [GRAPHICS]

    public static ApplicationSetting<double> WireThicknessScale { get; } = new("OpenGL", nameof(WireThicknessScale));
    public static ApplicationSetting<double> SkylightShadowResolutionScale { get; } = new("OpenGL", nameof(SkylightShadowResolutionScale));

    public static ApplicationSetting<bool> AllowGpuProcedurals { get; } = new("OpenGL", nameof(AllowGpuProcedurals));
    public static ApplicationSetting<bool> QuadBuffering { get; } = new("OpenGL", nameof(QuadBuffering));

    // --- [THEMES]

    public static ApplicationSetting<int> ApplicationVisualTheme { get; } = new("Themes", nameof(ApplicationVisualTheme));
    public static ApplicationSetting<int> CommandOptionsPresentationStyle { get; } = new("Themes", nameof(CommandOptionsPresentationStyle));
    public static ApplicationSetting<int> LeftSidebarWidth { get; } = new("Themes", nameof(LeftSidebarWidth));
    public static ApplicationSetting<int> RightSidebarWidth { get; } = new("Themes", nameof(RightSidebarWidth));

    public static ApplicationSetting<bool> UseVibrancy { get; } = new("Themes", nameof(UseVibrancy));
    public static ApplicationSetting<bool> LeftSidebarIsOpen { get; } = new("Themes", nameof(LeftSidebarIsOpen));
    public static ApplicationSetting<bool> RightSidebarIsOpen { get; } = new("Themes", nameof(RightSidebarIsOpen));

    public static ApplicationSetting<string> InspectorSidebarSections { get; } = new("Themes", nameof(InspectorSidebarSections));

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

    public static Seq<IO<IO<Unit>>> IconSizes(int stripHeight, int glyph, int row)
        => IO.lift(() => Fault.Unless(int.IsEvenInteger(row - glyph), RhinoReason.OutOfRange, (row, glyph))) switch {
            var even => (even >> Products.Scoped(static () => ItemPadding(owner: null).Height)).Map(inset => stripHeight - (2 * inset)) switch {
                var tab => Seq(
                    even >> ButtonPadding.Swap((row - glyph) / 2),
                    even >> ToolBarImageSize.Swap(glyph),
                    tab.Bind(TabIconSize.Swap),
                    tab.Bind(PanelButtonSize.Swap),
                    tab.Bind(OSnapIconSize.Swap),
                    tab.Bind(SelectionFilterIconSize.Swap)),
            },
        };

    public static IO<int> HistoryBand(RhinoDoc doc, Option<int> promptRow, int stack)
        => from settings in IO.lift(AppearanceSettings.GetCurrentState)
           from pitch in (from font in use(() => new Font(settings.CommandPromptFontName, settings.CommandPromptFontSize / 10f)) select (int)font.LineHeight).Bracket()
           from sites in Products.Scoped(() => Conversions.Required(FromDocument(owner: null, doc))).Bind(static found => IO.lift(found))
           from chrome in Products.Scoped(() => ((Control)StatusBar(sites)).Height + ResizerWidth(owner: null))
           let addend = promptRow.Match(Some: static at => at + 1, None: static () => 0)
           select ((stack - chrome - addend) / pitch * pitch) + addend;
}
