using System.ComponentModel.DataAnnotations;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AppearanceOptions(
    Option<RhinoTheme> Theme,
    bool DarkMode,
    CommandPromptLocation Prompt,
    CommandPromptStyle PromptStyle,
    bool Autocomplete,
    bool Fuzzy,
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int ToolbarIcons,
    [property: Range(Appearance.IconMinimum, Appearance.IconMaximum)] int TabIcons,
    [property: Range(Appearance.IconMinimum, Appearance.PanelIconMaximum)] int PanelButtons,
    [property: Range(Appearance.PaddingMinimum, Appearance.PaddingMaximum)] int ToolbarPadding,
    bool Sidebar,
    ChromeOptions Chrome,
    CrosshairOptions Crosshair) : IDomains<AppearanceOptions> {

    private Seq<RhinoTheme> Themes { get; init; }

    public static Seq<DomainRule<AppearanceOptions>> Domains { get; } = [
        DomainRule.Of<AppearanceOptions, RhinoTheme>(static options => options.Theme, static options => options.Themes),
    ];

    private static readonly Preference<(Option<RhinoTheme> Current, Seq<RhinoTheme> Available)> s_theme = Preference.Of(
        from listed in RhinoTheme.Listed
        let available = toSeq(listed.DistinctBy(static theme => theme.Name, StringComparer.Ordinal)).Strict()
        from name in available.IsEmpty ? IO.pure(Option<string>.None) : RhinoTheme.Current.Read
        select (Current: name.Bind(named => available.Find(theme => string.Equals(theme.Name, named, StringComparison.Ordinal))), Available: available),
        static choice =>
            from listed in RhinoTheme.Listed
            from admitted in IO.lift(() => Fault.Unless(choice.Current.ForAll(theme => listed.Exists(registered => registered == theme)), RhinoReason.Missing, choice.Current))
            from saved in RhinoTheme.Current.Write(choice.Current.Map(static theme => theme.Name))
            select unit);

    public static StateSource<AppearanceOptions> Source { get; } = Preference.Of(
        from theme in s_theme.Read
        from dark in Appearance.DarkMode.Read
        from prompt in Appearance.PromptLocation.Read
        from style in Appearance.PromptStyle.Read
        from autocomplete in Appearance.AutocompleteCommands.Read
        from fuzzy in Appearance.FuzzyAutocomplete.Read
        from toolbar in Appearance.ToolBarImageSize.Read
        from tab in Appearance.TabIconSize.Read
        from panel in Appearance.PanelButtonSize.Read
        from padding in Appearance.ButtonPadding.Read
        from sidebar in OpenToolbars.Sidebar.Read
        from chrome in Appearance.Chrome.Read
        from crosshair in Appearance.Crosshair.Read
        select new AppearanceOptions(theme.Current, dark, prompt, style, autocomplete, fuzzy, toolbar, tab, panel, padding, sidebar, chrome, crosshair) { Themes = theme.Available },
        static options => Preference.Swap(
            s_theme.Swap((options.Theme, options.Themes)),
            Appearance.DarkMode.Swap(options.DarkMode),
            Appearance.PromptLocation.Swap(options.Prompt),
            Appearance.PromptStyle.Swap(options.PromptStyle),
            Appearance.AutocompleteCommands.Swap(options.Autocomplete),
            Appearance.FuzzyAutocomplete.Swap(options.Fuzzy),
            Appearance.ToolBarImageSize.Swap(options.ToolbarIcons),
            Appearance.TabIconSize.Swap(options.TabIcons),
            Appearance.PanelButtonSize.Swap(options.PanelButtons),
            Appearance.ButtonPadding.Swap(options.ToolbarPadding),
            OpenToolbars.Sidebar.Swap(options.Sidebar),
            Appearance.Chrome.Swap(options.Chrome),
            Appearance.Crosshair.Swap(options.Crosshair)).Map(unit),
        Some(RhinoAppearance.Changed + AppSettings.Changed + SettingsNode.Application.Saved)).State;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoAppearance {
    public static HostEvent<Unit> Changed { get; } = (RhinoTheme.Changed + RhinoTheme.Current.Signal).PerTurn().Signal();

    // --- [SCALE]

    public static IO<float> Scale(Option<Control> owner = default, Option<RhinoDoc> doc = default)
        => IO.lift(() => Optional(Application.Instance).Bind(_ => {
            Option<Window> window = owner.Bind(static control => Optional(control.ParentWindow))
                || doc.Bind(static open => Optional(RhinoEtoApp.MainWindowForDocument(open)))
                || Optional(RhinoEtoApp.MainWindow);
            return window.Map(static held => held.LogicalPixelSize).Filter(ValidScale)
                || window.Bind(static held => Optional(held.Screen)).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale)
                || Optional(Screen.PrimaryScreen).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale);
        }).IfNone(1f)).OnMainThread;

    public static RectangleF Logical(System.Drawing.Rectangle device) {
        RectangleF screened = new(device.X, device.Y, device.Width, device.Height);
        return screened / Screen.FromRectangle(screened).LogicalPixelSize;
    }

    private static bool ValidScale(float scale) => float.IsFinite(scale) && scale > 0f;

    // --- [CHANGES]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply, HostEvent<Unit>? changed = null)
        => Scopes.Owned(
            from post in MainLoop.Mailbox<Unit, Unit>(_ => Guarded(owner, apply))
            let queued = post(unit, unit)
            from themed in (changed ?? Changed).Within(_ => queued, Delivery.Posted)
            from watched in owner.Traverse(control => Watching(control, queued)).As()
            from initial in Guarded(owner, apply)
            select unit).Map(unit).OnMainThread;

    private static IO<Unit> Guarded(Option<Control> owner, IO<Unit> apply)
        => IO.lift(() => owner.ForAll(static control => !control.IsDisposed)).Bind(live => when(live, apply).As());

    private static IO<Unit> Watching(Control control, IO<Unit> notify)
        => from themed in HostEvent.Of<EventArgs>(handler => control.ThemeChanged += handler, handler => control.ThemeChanged -= handler).Within(_ => notify, Delivery.Posted)
           from loaded in HostedView.Loaded(control,
               IO.lift(() => Optional(control.ParentWindow)).Bind(window => window.Traverse(parent =>
                   HostEvent.Of<EventArgs>(handler => parent.LogicalPixelSizeChanged += handler, handler => parent.LogicalPixelSizeChanged -= handler)
                       .Within(_ => notify, Delivery.Posted)).As()).Map(unit) >> notify)
           select unit;
}
