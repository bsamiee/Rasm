using System.ComponentModel;
using Eto.Drawing;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;
using Rhino.UI.Internal.TabPanels;
using Rhino.UI.Internal.TabPanels.Controls;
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

[Description("The parts around Rhino's views. File menu is Windows' alone")]
public sealed record ChromeOptions(
    Option<bool> FileMenu = default, bool TitleBar = true, bool StatusBar = true, bool ViewportTitles = true, bool ObjectSnapBar = true, bool SelectionFilterBar = true, bool LayoutShadow = true);

public sealed record CrosshairOptions(bool Visible = false, bool ScreenAxes = false, bool CursorVisible = false, double Pixels = 0d) {
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearance {
    public const int IconMinimum = 16;
    public const int IconMaximum = 64;
    public const int PanelIconMaximum = 24;
    public const int PaddingMinimum = 1;
    public const int PaddingMaximum = 5;

    private static readonly NamedCallback s_presentationStyle = new("Rhino.UI.Internal.DockBars.CommandLine.GetPresentationStyle");

    // --- [CHROME]

    public static Preference<bool> DarkMode { get; } = AppSettings.Of(
        IO.lift(static () => HostUtils.RunningInDarkMode),
        static dark => Calls.Accepted(() => dark ? AppearanceSettings.SetToDarkMode() : AppearanceSettings.SetToLightMode()));

    public static Preference<ChromeOptions> Chrome { get; } = Preference.Joined(new ChromeOptions(),
        Preference.Member(static (ChromeOptions held) => held.FileMenu, AppSettings.Of(
            IO.lift(static () => OperatingSystem.IsWindows() ? Some(AppearanceSettings.MenuVisible) : None),
            static shown => IO.lift(() => Fault.Unless(shown.IsNone || OperatingSystem.IsWindows(), RhinoReason.Unsupported, nameof(ChromeOptions.FileMenu))
                .Map(_ => shown.Iter(static visible => AppearanceSettings.MenuVisible = visible))))),
        Preference.Member(static (ChromeOptions held) => held.TitleBar, AppSettings.Setting(static () => AppearanceSettings.ShowTitleBar, static shown => AppearanceSettings.ShowTitleBar = shown)),
        Preference.Member(static (ChromeOptions held) => held.StatusBar, AppSettings.Setting(static () => AppearanceSettings.ShowStatusBar, static shown => AppearanceSettings.ShowStatusBar = shown)),
        Preference.Member(static (ChromeOptions held) => held.ViewportTitles,
            AppSettings.Setting(static () => AppearanceSettings.ShowViewportTitles, static shown => AppearanceSettings.ShowViewportTitles = shown)),
        Preference.Member(static (ChromeOptions held) => held.ObjectSnapBar, AppSettings.Setting(static () => AppearanceSettings.ShowOsnapBar, static shown => AppearanceSettings.ShowOsnapBar = shown)),
        Preference.Member(static (ChromeOptions held) => held.SelectionFilterBar,
            AppSettings.Setting(static () => AppearanceSettings.ShowSelectionFilterBar, static shown => AppearanceSettings.ShowSelectionFilterBar = shown)),
        Preference.Member(static (ChromeOptions held) => held.LayoutShadow, AppSettings.ShowLayoutDropShadow));

    public static Preference<CrosshairOptions> Crosshair { get; } = Preference.Joined(new CrosshairOptions(),
        Preference.Member(static (CrosshairOptions held) => held.ScreenAxes,
            AppSettings.Setting(static () => AppearanceSettings.CrosshairsAlignedToScreen, static aligned => AppearanceSettings.CrosshairsAlignedToScreen = aligned)),
        Preference.Member(static (CrosshairOptions held) => held.CursorVisible,
            AppSettings.Setting(static () => AppearanceSettings.ShowCursorWhenCrosshairsVisible, static shown => AppearanceSettings.ShowCursorWhenCrosshairsVisible = shown)),
        Preference.Member(static (CrosshairOptions held) => held.Pixels, AppSettings.Of(
            IO.lift(static () => AppearanceSettings.CrosshairScreenLength),
            static pixels => IO.lift(() => Fault.Unless(pixels is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, pixels).Map(_ => ignore(AppearanceSettings.CrosshairScreenLength = pixels))))),
        Preference.Member(static (CrosshairOptions held) => held.Color,
            AppSettings.Setting(static () => AppearanceSettings.CrosshairColor, static color => AppearanceSettings.CrosshairColor = color).Map(RhinoTheme.ToUnicolour, RhinoTheme.ToColor)),
        Preference.Member(static (CrosshairOptions held) => held.Visible, AppSettings.Setting(static () => AppearanceSettings.ShowCrosshairs, static shown => AppearanceSettings.ShowCrosshairs = shown)));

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
        static () => TabPanelSettings.TabIconSize, static size => TabPanelSettings.TabIconSize = size);

    public static Preference<int> ToolBarImageSize { get; } = SizeSetting(
        static () => Rhino.UI.Toolbar.BitmapSize.Height, static size => {
            Rhino.UI.Toolbar.BitmapSize = new System.Drawing.Size(size, size);
            OldCodeExtensions.RefreshIcons();
        });

    public static Preference<int> ButtonPadding { get; } = SizeSetting(
        static () => ToolbarSettings.Instance.Buttons.ButtonPadding, static size => ToolbarSettings.Instance.Buttons.ButtonPadding = size, PaddingMinimum, PaddingMaximum);

    public static Preference<int> PanelButtonSize { get; } = SizeSetting(
        static () => ToolbarSettings.Instance.Buttons.PanelButtonSize, static size => ToolbarSettings.Instance.Buttons.PanelButtonSize = size, maximum: PanelIconMaximum);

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
            from inset in Calls.Scoped(static () => BaseTabControlItem.ItemPadding.Height)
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
            from sites in Calls.Scoped(() => Conversions.Required(TabPanelDockSites.FromDocument(doc))).Bind(static found => IO.lift(found))
            from chrome in Calls.Scoped(() => sites.StatusBar.Height + DockSiteResizer.ResizerWidth)
            let addend = promptRow.Match(Some: static at => at + 1L, None: static () => 0L)
            let available = stack - chrome - addend
            from fits in IO.lift(Fault.Unless(addend >= 0 && available >= 0, RhinoReason.OutOfRange, (stack, chrome, addend)))
            select checked((int)(available / pitch * pitch + addend))).OnMainThread;
}
