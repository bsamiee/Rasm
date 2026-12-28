using System.ComponentModel;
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

[Description("What a person chooses for Rhino's look, for a page or a panel of a plug-in")]
public sealed record AppearanceOptions : IDomains<AppearanceOptions> {
    public Option<RhinoTheme> Theme { get; init; }
    public bool DarkMode { get; init; }
    public CommandPromptLocation Prompt { get; init; } = CommandPromptLocation.SeparatePanel;
    public CommandPromptStyle PromptStyle { get; init; }
    public bool Autocomplete { get; init; } = true;
    public bool Fuzzy { get; init; } = true;

    [Range(Appearance.IconMinimum, Appearance.IconMaximum)]
    public int ToolbarIcons { get; init; } = Appearance.IconMinimum;

    [Range(Appearance.IconMinimum, Appearance.IconMaximum)]
    public int TabIcons { get; init; } = Appearance.IconMinimum;

    [Range(Appearance.IconMinimum, Appearance.PanelIconMaximum)]
    public int PanelButtons { get; init; } = Appearance.IconMinimum;

    [Range(Appearance.PaddingMinimum, Appearance.PaddingMaximum)]
    public int ToolbarPadding { get; init; } = Appearance.PaddingMinimum;

    public bool Sidebar { get; init; }
    public ChromeOptions Chrome { get; init; } = new();
    public CrosshairOptions Crosshair { get; init; } = new();

    public static Seq<DomainRule<AppearanceOptions>> Domains { get; } = [
        DomainRule.Of<AppearanceOptions, RhinoTheme>(static options => options.Theme, static _ => RhinoTheme.Listed),
    ];

    public static StateSource<AppearanceOptions> Source { get; } = Preference.Joined(new AppearanceOptions(),
        Preference.Member(static (AppearanceOptions held) => held.Theme, RhinoTheme.Chosen),
        Preference.Member(static (AppearanceOptions held) => held.DarkMode, Appearance.DarkMode),
        Preference.Member(static (AppearanceOptions held) => held.Prompt, Appearance.PromptLocation),
        Preference.Member(static (AppearanceOptions held) => held.PromptStyle, Appearance.PromptStyle),
        Preference.Member(static (AppearanceOptions held) => held.Autocomplete, Appearance.AutocompleteCommands),
        Preference.Member(static (AppearanceOptions held) => held.Fuzzy, Appearance.FuzzyAutocomplete),
        Preference.Member(static (AppearanceOptions held) => held.ToolbarIcons, Appearance.ToolBarImageSize),
        Preference.Member(static (AppearanceOptions held) => held.TabIcons, Appearance.TabIconSize),
        Preference.Member(static (AppearanceOptions held) => held.PanelButtons, Appearance.PanelButtonSize),
        Preference.Member(static (AppearanceOptions held) => held.ToolbarPadding, Appearance.ButtonPadding),
        Preference.Member(static (AppearanceOptions held) => held.Sidebar, OpenToolbars.Sidebar),
        Preference.Member(static (AppearanceOptions held) => held.Chrome, Appearance.Chrome),
        Preference.Member(static (AppearanceOptions held) => held.Crosshair, Appearance.Crosshair)).State;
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
