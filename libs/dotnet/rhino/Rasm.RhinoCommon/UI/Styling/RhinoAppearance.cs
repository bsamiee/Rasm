using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Resources;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HostFont(Fonts.Style Style, Fonts.Size Size) {
    public IO<System.Drawing.Font> Read => IO.lift(() => Fonts.GetUiFont(Style, Size)).OnMainThread;

    public IO<TextFace> Face => Read.Map(static font => new TextFace {
        Family = font.Name,
        Weight = font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal,
        Italic = font.Italic,
    });
}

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
            select unit,
        Some((RhinoTheme.Current.Signal + RhinoTheme.Changed).PerTurn().Signal()));

    public static StateSource<AppearanceOptions> Source { get; } = StateSource.Join(
        s_theme.State,
        Appearance.Choices,
        OpenToolbars.Sidebar.State,
        Appearance.Chrome.State,
        Appearance.Crosshair.State,
        static (theme, choices, sidebar, chrome, crosshair) => new AppearanceOptions(
            theme.Current, choices.Dark, choices.Prompt, choices.Style, choices.Autocomplete, choices.Fuzzy,
            choices.ToolbarIcons, choices.TabIcons, choices.PanelButtons, choices.ToolbarPadding, sidebar, chrome, crosshair) { Themes = theme.Available },
        static options => ((options.Theme, options.Themes),
            new InterfaceChoices(options.DarkMode, options.Prompt, options.PromptStyle, options.Autocomplete, options.Fuzzy,
                options.ToolbarIcons, options.TabIcons, options.PanelButtons, options.ToolbarPadding), options.Sidebar, options.Chrome, options.Crosshair));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoAppearance {
    public static HostEvent<Unit> Changed { get; } = (RhinoTheme.Changed + RhinoTheme.Current.Signal).PerTurn().Signal();

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => IO.lift(() => {
            Eto.Drawing.Font? font = OperatingSystem.IsMacOS() ? null : EtoFonts.NormalFont;
            return platform with {
                Palette = platform.Palette with {
                    Ground = RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                    Ink = RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
                },
                Face = font is null ? platform.Face : platform.Face.Combine(EtoAppearance.Face(font)),
                TextSize = font?.Size ?? platform.TextSize,
                Format = doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture)),
            };
        }).OnMainThread;

    public static IO<Option<SolvedTheme>> Solved(RhinoDoc doc, Shaping shaping)
        => IO.lift(() => Optional(RhinoEtoApp.MainWindowForDocument(doc)))
            .Bind(window => window.Traverse(main => Hosted(doc, shaping, main)).As())
            .OnMainThread;

    public static IO<Unit> Applied(Option<Eto.Forms.Control> owner, IO<Unit> apply)
        => Scopes.Owned(Changed.Within(_ => apply) >> owner.Traverse(control => Watching(control, apply)).As() >> apply).Map(unit).OnMainThread;

    private static IO<SolvedTheme> Hosted(RhinoDoc doc, Shaping shaping, Eto.Forms.Window main)
        => from platform in EtoAppearance.Read(main, shaping)
           from host in Over(platform, Some(doc))
           from solved in IO.lift(Theme.Of(host).Solved(host))
           select solved;

    private static IO<Unit> Watching(Eto.Forms.Control control, IO<Unit> apply)
        => from themed in Scopes.Acquired(EtoAppearance.Watch(control, IO.lift(() => ignore(Session.Run(apply.OnMainThread)))))
           from window in IO.lift(() => Optional(control as Eto.Forms.Window ?? control.ParentWindow))
           from scaled in window.Map(parent => HostEvent.Of<EventArgs>(
                   handler => parent.LogicalPixelSizeChanged += handler, handler => parent.LogicalPixelSizeChanged -= handler))
               .IfNone(HostEvent.Empty<EventArgs>()).Within(_ => apply)
           select unit;
}
