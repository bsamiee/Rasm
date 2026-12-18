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
using Rhino.Commands;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandPromptStyle { Links, Graphical, Buttons }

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
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int ToolbarIcons,
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int TabIcons,
    [property: Range(Appearance.IconMinimum, Appearance.PanelIconMaximum)] int PanelButtons,
    [property: Range(Appearance.PaddingMinimum, Appearance.PaddingMaximum)] int ToolbarPadding);

public sealed record ChromeOptions(
    Option<bool> FileMenu, bool TitleBar, bool StatusBar, bool ViewportTitles, bool ObjectSnapBar, bool SelectionFilterBar, bool LayoutShadow);

public sealed record CrosshairOptions(
    bool Visible, bool ScreenAxes, bool CursorVisible, double Pixels, Unicolour Color);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearance {

    internal const int IconMinimum = 16;
    internal const int IconMaximum = 64;
    internal const int PanelIconMaximum = 24;
    internal const int PaddingMinimum = 1;
    internal const int PaddingMaximum = 5;

    // --- [HOST_SETTINGS]

    private const string IToolbarSettings = "Rhino.UI.Internal.TabPanels.IToolbarSettings, Rhino.UI";
    private const string ToolbarButtonSettings = "Rhino.UI.Internal.TabPanels.ToolbarButtonSettings, Rhino.UI";
    private const string TabPanelDockSites = "Rhino.UI.Internal.TabPanels.TabPanelDockSites, Rhino.UI";
    private const string PresentationStyleCallback = "Rhino.UI.Internal.DockBars.CommandLine.GetPresentationStyle";

    private static object ToolbarButtons => Buttons(Instance(owner: null));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "set_TabIconSize")]
    private static extern void TabPanelIconSize([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.TabPanelSettings, Rhino.UI")] object? owner, int value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_ItemPadding")]
    private static extern Size ItemPadding([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.Controls.BaseTabControlItem, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_Instance")]
    [return: UnsafeAccessorType(IToolbarSettings)]
    private static extern object Instance([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.ToolbarSettings, Rhino.UI")] object? owner);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Buttons")]
    [return: UnsafeAccessorType(ToolbarButtonSettings)]
    private static extern object Buttons([UnsafeAccessorType(IToolbarSettings)] object settings);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_ButtonPadding")]
    private static extern int GetButtonPadding([UnsafeAccessorType(ToolbarButtonSettings)] object buttons);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_ButtonPadding")]
    private static extern void SetButtonPadding([UnsafeAccessorType(ToolbarButtonSettings)] object buttons, int size);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PanelButtonSize")]
    private static extern int GetPanelButtonSize([UnsafeAccessorType(ToolbarButtonSettings)] object buttons);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_PanelButtonSize")]
    private static extern void SetPanelButtonSize([UnsafeAccessorType(ToolbarButtonSettings)] object buttons, int size);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void RefreshIcons([UnsafeAccessorType("Rhino.UI.Internal.TabPanels.OldCodeExtensions, Rhino.UI")] object? owner);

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
    private static readonly SettingsNode s_appearance = SettingsNode.Options.Child("Appearance");
    private static readonly SettingsNode s_graphics = SettingsNode.Options.Child("OpenGL");
    private static readonly SettingsNode s_themes = SettingsNode.Options.Child("Themes");
    private static readonly SettingsNode s_runtime = SettingsNode.Application.Child("UI").Child("Settings");

    private static Preference<Option<T>> Stored<T>(SettingsNode section, [CallerMemberName] string key = "") where T : notnull => Preference.Stored<T>(section, new Key.Named(key));

    // --- [MODES]

    public static Preference<bool> DarkMode { get; } =
        Preference.Of(
            IO.lift(static () => HostUtils.RunningInDarkMode).OnMainThread,
            static dark => Calls.Accepted(() => dark switch {
                true => AppearanceSettings.SetToDarkMode(),
                false => AppearanceSettings.SetToLightMode(),
            }).OnMainThread,
            Some(AppSettings.Changed));

    // --- [CHROME]

    public static Preference<ChromeOptions> Chrome { get; } = Preference.Of(
        IO.lift(static () => new ChromeOptions(
            OperatingSystem.IsWindows() ? Some(AppearanceSettings.MenuVisible) : None,
            AppearanceSettings.ShowTitleBar, AppearanceSettings.ShowStatusBar, AppearanceSettings.ShowViewportTitles,
            AppearanceSettings.ShowOsnapBar, AppearanceSettings.ShowSelectionFilterBar, AppearanceSettings.ShowLayoutDropShadow)).OnMainThread,
        static options => (from valid in IO.lift(() => Fault.Unless(options.FileMenu.IsNone || OperatingSystem.IsWindows(), RhinoReason.Unsupported, nameof(ChromeOptions.FileMenu)))
                           from changed in Preference.Swap(
                               options.FileMenu.Traverse(shown => Change(static () => AppearanceSettings.MenuVisible, static value => AppearanceSettings.MenuVisible = value, shown))
                                   .As().Map(static restore => restore.IfNone(unitIO)),
                               Change(static () => AppearanceSettings.ShowTitleBar, static value => AppearanceSettings.ShowTitleBar = value, options.TitleBar),
                               Change(static () => AppearanceSettings.ShowStatusBar, static value => AppearanceSettings.ShowStatusBar = value, options.StatusBar),
                               Change(static () => AppearanceSettings.ShowViewportTitles, static value => AppearanceSettings.ShowViewportTitles = value, options.ViewportTitles),
                               Change(static () => AppearanceSettings.ShowOsnapBar, static value => AppearanceSettings.ShowOsnapBar = value, options.ObjectSnapBar),
                               Change(static () => AppearanceSettings.ShowSelectionFilterBar, static value => AppearanceSettings.ShowSelectionFilterBar = value, options.SelectionFilterBar),
                               Change(static () => AppearanceSettings.ShowLayoutDropShadow, static value => AppearanceSettings.ShowLayoutDropShadow = value, options.LayoutShadow))
                           select unit).OnMainThread,
        Some(AppSettings.Changed.PerTurn().Signal()));

    public static Preference<CrosshairOptions> Crosshair { get; } = Preference.Of(
        IO.lift(static () => new CrosshairOptions(
            AppearanceSettings.ShowCrosshairs, AppearanceSettings.CrosshairsAlignedToScreen, AppearanceSettings.ShowCursorWhenCrosshairsVisible,
            AppearanceSettings.CrosshairScreenLength, RhinoTheme.ToUnicolour(AppearanceSettings.CrosshairColor))).OnMainThread,
        static options => (from valid in IO.lift(() => Fault.Unless(double.IsFinite(options.Pixels) && options.Pixels >= 0, RhinoReason.OutOfRange, options.Pixels))
                           from changed in Preference.Swap(
                               Change(static () => AppearanceSettings.CrosshairsAlignedToScreen, static value => AppearanceSettings.CrosshairsAlignedToScreen = value, options.ScreenAxes),
                               Change(static () => AppearanceSettings.ShowCursorWhenCrosshairsVisible, static value => AppearanceSettings.ShowCursorWhenCrosshairsVisible = value,
                                   options.CursorVisible),
                               Change(static () => AppearanceSettings.CrosshairScreenLength, static value => AppearanceSettings.CrosshairScreenLength = value, options.Pixels),
                               Change(static () => AppearanceSettings.CrosshairColor, static value => AppearanceSettings.CrosshairColor = value, RhinoTheme.ToColor(options.Color)),
                               Change(static () => AppearanceSettings.ShowCrosshairs, static value => AppearanceSettings.ShowCrosshairs = value, options.Visible))
                           select unit).OnMainThread,
        Some(AppSettings.Changed.PerTurn().Signal()));

    private static IO<IO<Unit>> Change<T>(Func<T> read, Action<T> write, T value) where T : notnull
        => IO.lift(read).Bind(prior => Preference.Same(prior, value) ? IO.pure(unitIO) : Preference.Exchange(
            IO.lift(() => write(value)),
            IO.lift(() => write(prior))));

    // --- [PROMPT]

    public static Preference<CommandPromptLocation> PromptLocation { get; } =
        Preference.Of(
            ReadPromptLocation(),
            static location => from admitted in CommandMode($"_Location=_{location.Name}")
                               from observed in ReadPromptLocation()
                               from completed in IO.lift(Fault.Unless(observed == location, RhinoReason.Unfinished, (location, observed)))
                               select unit,
            Some(SettingsNode.Application.Saved));

    private static readonly Preference<Option<CommandPromptStyle>> s_promptStyle =
        Stored<CommandPromptStyle>(SettingsNode.Options, nameof(CommandPromptStyle));

    public static Preference<CommandPromptStyle> PromptStyle { get; } =
        Preference.Of(
            ReadPromptStyle(),
            static style => from known in IO.lift(Conversions.Known(style))
                            from admitted in CommandMode($"_Style=_{known}")
                            from observed in ReadPromptStyle()
                            from completed in IO.lift(Fault.Unless(observed == known, RhinoReason.Unfinished, (known, observed)))
                            select unit,
            Some(SettingsNode.Application.Saved));

    public static Preference<bool> AutocompleteCommands { get; } = Preference.Of(s_appearance, new Key.Named(nameof(AutocompleteCommands)), fallback: true);

    public static Preference<bool> FuzzyAutocomplete { get; } = Preference.Of(s_appearance, new Key.Named(nameof(FuzzyAutocomplete)), fallback: true);

    private static IO<CommandPromptLocation> ReadPromptLocation()
        => (from args in use(static () => new NamedParametersEventArgs())
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(PresentationStyleCallback, args), RhinoReason.Unsupported, PresentationStyleCallback))
            from location in IO.lift(() => args.TryGetInt("mode", out int mode) && CommandPromptLocation.TryGet(mode, out CommandPromptLocation? held)
                ? (Fin<CommandPromptLocation>)held
                : Fault.Of(RhinoReason.Missing, PresentationStyleCallback))
            select location).Bracket().OnMainThread;

    private static IO<CommandPromptStyle> ReadPromptStyle()
        => s_promptStyle.Read.Bind(static stored => stored.Match(
            Some: static style => IO.lift(Conversions.Known(style)),
            None: static () => ReadPromptLocation().Map(static location => location.Style)));

    private static IO<Unit> CommandMode(string option)
        => (from eligible in IO.lift(static () => (
                Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unsupported, nameof(CommandMode)),
                Fault.Unless(!Command.InCommand() || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, nameof(CommandMode)))
                .Apply(static (_, _) => unit).As())
            from admitted in Calls.Accepted(() => RhinoApp.RunScript($"-_CommandMode {option} _Enter", echo: false))
            select unit).OnMainThread;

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

    public static Preference<Option<bool>> AutoHideGuides { get; } = Stored<bool>(SettingsNode.Options.Child("SmartTrack"));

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

    public static Preference<Option<NodaTime.Duration>> TextChangingDelay { get; } = Delay(Stored<double>(s_runtime, "TextChangingEventsDelay"));

    public static Preference<Option<NodaTime.Duration>> StepDelay { get; } = Delay(Stored<double>(s_runtime, "StepEventsDelay"));

    private static Preference<Option<NodaTime.Duration>> Delay(Preference<Option<double>> seconds)
        => seconds.Map(static stored => stored.Map(NodaTime.Duration.FromSeconds), static delay => delay.Map(static held => held.TotalSeconds));

    // --- [ICONS]

    public static Preference<int> TabIconSize { get; } =
        Preference.Of(
            Calls.Scoped(static () => Rhino.UI.Toolbar.TabSize.Height).OnMainThread,
            static size => (IO.lift(() => Fault.Unless(size is >= IconMinimum and <= IconMaximum, RhinoReason.OutOfRange, size))
                >> Calls.Scoped(() => TabPanelIconSize(owner: null, size))).OnMainThread,
            Some(SettingsNode.Application.Saved));

    public static Preference<int> ToolBarImageSize { get; } =
        Preference.Of(
            Calls.Scoped(static () => Rhino.UI.Toolbar.BitmapSize.Height).OnMainThread,
            static size => (IO.lift(() => Fault.Unless(size is >= IconMinimum and <= IconMaximum, RhinoReason.OutOfRange, size))
                >> Calls.Scoped(() => Rhino.UI.Toolbar.BitmapSize = new System.Drawing.Size(size, size))
                >> Calls.Scoped(static () => RefreshIcons(owner: null))).OnMainThread,
            Some(SettingsNode.Application.Saved));

    public static Preference<int> ButtonPadding { get; } = Button(GetButtonPadding, SetButtonPadding, PaddingMinimum, PaddingMaximum);

    public static Preference<int> PanelButtonSize { get; } = Button(GetPanelButtonSize, SetPanelButtonSize, IconMinimum, PanelIconMaximum);

    public static Preference<Option<int>> OSnapIconSize { get; } = Stored<int>(SettingsNode.Application);

    public static Preference<Option<int>> SelectionFilterIconSize { get; } = Stored<int>(SettingsNode.Application);

    private static Preference<int> Button(Func<object, int> read, Action<object, int> write, int minimum, int maximum)
        => Preference.Of(
            Calls.Scoped(() => read(ToolbarButtons)).OnMainThread,
            size => (IO.lift(() => Fault.Unless(size >= minimum && size <= maximum, RhinoReason.OutOfRange, size))
                >> Calls.Scoped(() => write(ToolbarButtons, size))).OnMainThread,
            Some(SettingsNode.Application.Saved));

    // --- [DENSITY]

    public static IO<IO<Unit>> IconSizes(int stripHeight, int glyph, int row)
        => (from valid in IO.lift(() => Fault.Unless(glyph is >= IconMinimum and <= IconMaximum && row >= glyph && int.IsEvenInteger(row - glyph),
                RhinoReason.OutOfRange, (row, glyph)))
            from inset in Calls.Scoped(static () => ItemPadding(owner: null).Height)
            from sized in IO.lift(Fault.Unless(stripHeight > 2L * inset && inset >= 0, RhinoReason.OutOfRange, (stripHeight, inset)))
            let tab = stripHeight - 2 * inset
            from fits in IO.lift(() => Fault.Unless(tab is >= IconMinimum and <= IconMaximum, RhinoReason.OutOfRange, tab))
            from restore in Preference.Swap(
                ButtonPadding.Swap((row - glyph) / 2), ToolBarImageSize.Swap(glyph), TabIconSize.Swap(tab), PanelButtonSize.Swap(int.Min(tab, PanelIconMaximum)),
                OSnapIconSize.Swap(Some(tab)), SelectionFilterIconSize.Swap(Some(tab)))
            select restore).OnMainThread;

    public static IO<int> HistoryBand(RhinoDoc doc, Option<int> promptRow, int stack)
        => (from settings in IO.lift(AppearanceSettings.GetCurrentState)
            from pitch in (from font in use(() => new Font(settings.CommandPromptFontName, settings.CommandPromptFontSize / 10f)) select (int)font.LineHeight).Bracket()
            from measured in IO.lift(Fault.Unless(pitch > 0, RhinoReason.OutOfRange, pitch))
            from sites in Calls.Scoped(() => Conversions.Required(FromDocument(owner: null, doc))).Bind(static found => IO.lift(found))
            from chrome in Calls.Scoped(() => ((Control)StatusBar(sites)).Height + ResizerWidth(owner: null))
            let addend = promptRow.Match(Some: static at => at + 1L, None: static () => 0L)
            let available = stack - chrome - addend
            from fits in IO.lift(Fault.Unless(addend >= 0 && available >= 0, RhinoReason.OutOfRange, (stack, chrome, addend)))
            select checked((int)(available / pitch * pitch + addend))).OnMainThread;

    // --- [INDICATORS]

    private static unsafe Fin<bool> Indicators(Option<bool> shown) => Native.Value<bool>(nameof(SurfaceIndicators), prior => Shown(shown, prior));

    private static unsafe rhino_status Shown(Option<bool> shown, bool* prior) {
        fixed (bool* wanted = shown.ToSeq().AsSpan())
            return HostNative.rhino_surface_indicators_set(wanted, prior);
    }

    // --- [CHOICES]

    public static StateSource<InterfaceChoices> Choices { get; } = Preference.Of(
        from dark in DarkMode.Read
        from prompt in PromptLocation.Read
        from style in s_promptStyle.Read
        from known in IO.lift(Conversions.Known(style.IfNone(prompt.Style)))
        from autocomplete in AutocompleteCommands.Read
        from fuzzy in FuzzyAutocomplete.Read
        from toolbar in ToolBarImageSize.Read
        from tab in TabIconSize.Read
        from panel in PanelButtonSize.Read
        from padding in ButtonPadding.Read
        select new InterfaceChoices(dark, prompt, known, autocomplete, fuzzy, toolbar, tab, panel, padding),
        static choices => Preference.Swap(
            DarkMode.Swap(choices.Dark),
            PromptLocation.Swap(choices.Prompt),
            PromptStyle.Swap(choices.Style),
            AutocompleteCommands.Swap(choices.Autocomplete),
            FuzzyAutocomplete.Swap(choices.Fuzzy),
            ToolBarImageSize.Swap(choices.ToolbarIcons),
            TabIconSize.Swap(choices.TabIcons),
            PanelButtonSize.Swap(choices.PanelButtons),
            ButtonPadding.Swap(choices.ToolbarPadding)).Map(unit),
        Some(AppSettings.Changed + SettingsNode.Application.Saved)).State;
}
