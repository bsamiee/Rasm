using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandPromptStyle { Links, Graphical, Buttons }

[SmartEnum<int>]
public sealed partial class CommandPromptLocation {
    public static readonly CommandPromptLocation SeparatePanel = new(0, nameof(SeparatePanel), CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation SideBar = new(1, nameof(SideBar), CommandPromptStyle.Graphical);
    public static readonly CommandPromptLocation CommandHistory = new(2, nameof(CommandHistory), CommandPromptStyle.Links);

    public string Name { get; }

    public CommandPromptStyle Style { get; }
}

public sealed record ChromeOptions(
    Option<bool> FileMenu, bool TitleBar, bool StatusBar, bool ViewportTitles, bool ObjectSnapBar, bool SelectionFilterBar, bool LayoutShadow);

public sealed record CrosshairOptions(
    bool Visible, bool ScreenAxes, bool CursorVisible, double Pixels, Unicolour Color);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearance {
    public const int IconMinimum = 16;
    public const int IconMaximum = 64;
    public const int PanelIconMaximum = 24;
    public const int PaddingMinimum = 1;
    public const int PaddingMaximum = 5;

    private const string IToolbarSettings = "Rhino.UI.Internal.TabPanels.IToolbarSettings, Rhino.UI";
    private const string ToolbarButtonSettings = "Rhino.UI.Internal.TabPanels.ToolbarButtonSettings, Rhino.UI";
    private const string TabPanelDockSites = "Rhino.UI.Internal.TabPanels.TabPanelDockSites, Rhino.UI";
    private static readonly NamedCallback s_presentationStyle = new("Rhino.UI.Internal.DockBars.CommandLine.GetPresentationStyle");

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

    // --- [CHROME]

    public static Preference<bool> DarkMode { get; } = AppSettings.Of(
        IO.lift(static () => HostUtils.RunningInDarkMode),
        static dark => Calls.Accepted(() => dark ? AppearanceSettings.SetToDarkMode() : AppearanceSettings.SetToLightMode()));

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
                               AppSettings.ShowLayoutDropShadow.Swap(options.LayoutShadow))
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

    public static Preference<CommandPromptLocation> PromptLocation { get; } = Prompt(
        s_presentationStyle.Call(static _ => { },
            static args => args.TryGetInt("mode", out int mode) && CommandPromptLocation.TryGet(mode, out CommandPromptLocation? location) ? Some(location) : None)
            .MapFail(static error => error.HasReason(RhinoReason.Declined) ? Fault.Of(RhinoReason.Unsupported, s_presentationStyle.Name, inner: error) : error),
        static location => $"_Location=_{location.Name}");

    private static readonly Preference<Option<CommandPromptStyle>> s_promptStyle =
        Preference.Stored<CommandPromptStyle>(SettingsNode.Options, new Key.Named(nameof(CommandPromptStyle)));

    public static Preference<CommandPromptStyle> PromptStyle { get; } = Prompt(
        s_promptStyle.Read.Bind(static stored => stored.Match(
            Some: static style => IO.lift(Conversions.Known(style)),
            None: static () => PromptLocation.Read.Map(static location => location.Style))),
        static style => Conversions.Known(style).Map(static known => $"_Style=_{known}"));

    private static Preference<T> Prompt<T>(IO<T> read, Func<T, Fin<string>> option) where T : notnull
        => Preference.Of(read,
            value => from admitted in IO.lift(option(value)).Bind(CommandMode)
                     from observed in read
                     from completed in IO.lift(Fault.Unless(Preference.Same(observed, value), RhinoReason.Unfinished, (value, observed)))
                     select unit,
            Some(SettingsNode.Application.Saved));

    private static readonly SettingsNode s_autocomplete = SettingsNode.Options.Child("Appearance");

    public static Preference<bool> AutocompleteCommands { get; } = Preference.Of(s_autocomplete, new Key.Named(nameof(AutocompleteCommands)), fallback: true);

    public static Preference<bool> FuzzyAutocomplete { get; } = Preference.Of(s_autocomplete, new Key.Named(nameof(FuzzyAutocomplete)), fallback: true);

    private static IO<Unit> CommandMode(string option)
        => (from eligible in IO.lift(static () => (
                Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unsupported, nameof(CommandMode)),
                Fault.Unless(!Rhino.Commands.Command.InCommand() || Rhino.Commands.Command.InScriptRunnerCommand(), RhinoReason.Unavailable, nameof(CommandMode)))
                .Apply(static (_, _) => unit).As())
            from admitted in Calls.Accepted(() => RhinoApp.RunScript($"-_CommandMode {option} _Enter", echo: false))
            select unit).OnMainThread;

    // --- [INDICATORS]

    public static Preference<bool> SurfaceIndicators { get; } = Preference.Of(
        IO.lift(static () => ViewAids().Map(static held => held.uv_indicators)).OnMainThread, static shown => IO.lift(() => ViewAids(shown)).OnMainThread.Map(static _ => unit));

    public static Fin<float> WorldAxesIconSize => ViewAids().Map(static aids => 2f * aids.axes_icon_length + 4f * aids.axes_icon_label_radius);

    private static unsafe Fin<rhino_view_aids> ViewAids(Option<bool> surfaceIndicators = default)
        => Native.Value<rhino_view_aids>(nameof(ViewAids), prior => Native.Sent(surfaceIndicators, shown => HostNative.rhino_view_aids_exchange(shown, prior)));

    // --- [ICONS]

    public static Preference<int> TabIconSize { get; } = SizeSetting(
        static () => Rhino.UI.Toolbar.TabSize.Height, static size => TabPanelIconSize(owner: null, size));

    public static Preference<int> ToolBarImageSize { get; } = SizeSetting(
        static () => Rhino.UI.Toolbar.BitmapSize.Height, static size => {
            Rhino.UI.Toolbar.BitmapSize = new System.Drawing.Size(size, size);
            RefreshIcons(owner: null);
        });

    public static Preference<int> ButtonPadding { get; } = SizeSetting(
        static () => GetButtonPadding(ToolbarButtons), static size => SetButtonPadding(ToolbarButtons, size), PaddingMinimum, PaddingMaximum);

    public static Preference<int> PanelButtonSize { get; } = SizeSetting(
        static () => GetPanelButtonSize(ToolbarButtons), static size => SetPanelButtonSize(ToolbarButtons, size), maximum: PanelIconMaximum);

    public static Preference<Option<int>> OSnapIconSize { get; } = Preference.Stored<int>(SettingsNode.Application, new Key.Named(nameof(OSnapIconSize)));

    public static Preference<Option<int>> SelectionFilterIconSize { get; } = Preference.Stored<int>(SettingsNode.Application, new Key.Named(nameof(SelectionFilterIconSize)));

    private static Preference<int> SizeSetting(Func<int> read, Action<int> write, int minimum = IconMinimum, int maximum = IconMaximum)
        => Preference.Of(Calls.Scoped(read).OnMainThread,
            size => (IO.lift(Fault.Unless(size >= minimum && size <= maximum, RhinoReason.OutOfRange, size)) >> Calls.Scoped(() => write(size))).OnMainThread,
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
}
