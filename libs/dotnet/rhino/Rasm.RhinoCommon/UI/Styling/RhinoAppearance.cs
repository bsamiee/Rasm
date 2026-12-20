using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Eto.Styling;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HostFont(Fonts.Style Style, Fonts.Size Size) {
    public IO<System.Drawing.Font> Read => IO.lift(() => Fonts.GetUiFont(Style, Size)).OnMainThread;

    public IO<Eto.Drawing.Font> UiFont
        => IO.lift(() => Optional(Eto.Forms.Application.Instance)
            .ToFin(Fault.Of(RhinoReason.Unavailable, this))
            .Map(_ => EtoFonts.GetUiFont(Style, Size))).OnMainThread;

    public IO<TextFace> Face
        => IO.lift(() => !OperatingSystem.IsMacOS() && Eto.Forms.Application.Instance is not null)
            .Bind(eto => eto
                ? UiFont.Map(EtoAppearance.Face)
                : Read.Map(static font => new TextFace {
                    Family = font.Name,
                    Weight = font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal,
                    Italic = font.Italic,
                }));
}

public sealed record AppearanceInputs(
    Palette Palette,
    TextFace Face,
    float TextSize,
    float Scale,
    bool DarkMode,
    Option<Skin> Skin,
    QuantityFormat Format) {
    public HostAppearance ToHostAppearance(Shaping shaping, Option<HostAppearance> platform = default)
        => platform.Match(
            Some: host => host with {
                Palette = host.Palette with {
                    Ground = Palette.Ground,
                    Ink = Palette.Ink,
                },
                Face = OperatingSystem.IsMacOS() ? host.Face : host.Face.Combine(Face),
                TextSize = OperatingSystem.IsMacOS() ? host.TextSize : TextSize,
                Format = Format,
            },
            None: () => new HostAppearance(
                Palette,
                Face,
                TextSize,
                float.Max(20f, MathF.Ceiling(TextSize * 1.9f)),
                Rounding.Standard.Share,
                NodaTime.Duration.FromSeconds(1d / 30d),
                Format,
                shaping));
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
    private static readonly HostFont s_normalFont = new(Fonts.Style.Regular, Fonts.Size.Normal);

    public static HostEvent<Unit> Changed { get; } = (RhinoTheme.Changed + RhinoTheme.Current.Signal).PerTurn().Signal();

    public static IO<float> Scale(Option<Eto.Forms.Control> owner = default, Option<RhinoDoc> doc = default)
        => IO.lift(() => {
            if (Eto.Forms.Application.Instance is null)
                return 1f;
            Option<Eto.Forms.Window> window = owner.Bind(static control => Optional(control as Eto.Forms.Window ?? control.ParentWindow))
                || doc.Bind(static open => Optional(RhinoEtoApp.MainWindowForDocument(open)))
                || Optional(RhinoEtoApp.MainWindow);
            return (window.Map(static held => held.LogicalPixelSize).Filter(ValidScale)
                || window.Bind(static held => Optional(held.Screen)).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale)
                || Optional(Eto.Forms.Screen.PrimaryScreen).Map(static screen => screen.LogicalPixelSize).Filter(ValidScale))
                .IfNone(1f);
        }).OnMainThread;

    public static IO<AppearanceInputs> Inputs(Option<Eto.Forms.Control> owner = default, Option<RhinoDoc> doc = default)
        => (from scale in Scale(owner, doc)
            from face in s_normalFont.Face
            from textSize in !OperatingSystem.IsMacOS() && Eto.Forms.Application.Instance is not null
                ? s_normalFont.UiFont.Map(static font => font.Size)
                : s_normalFont.Read.Map(static font => font.SizeInPoints)
            from snapshot in IO.lift(() => {
                Palette palette = new(
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.ActiveCaption)));
                QuantityFormat format = doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture));
                return new AppearanceInputs(palette, face, textSize, scale, HostUtils.RunningInDarkMode, Optional(Skin.ActiveSkin), format);
            })
            select snapshot).OnMainThread;

    public static IO<HostAppearance> Early(Shaping shaping, Option<RhinoDoc> doc = default)
        => Inputs(None, doc).Map(inputs => inputs.ToHostAppearance(shaping));

    public static IO<SolvedTheme> SolvedEarly(Shaping shaping, Option<RhinoDoc> doc = default)
        => Early(shaping, doc).Bind(static host => IO.lift(Theme.Of(host).Solved(host)));

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => Inputs(None, doc).Map(inputs => inputs.ToHostAppearance(platform.Shaping, Some(platform)));

    public static IO<Option<SolvedTheme>> Solved(RhinoDoc doc, Shaping shaping)
        => IO.lift(() => Eto.Forms.Application.Instance is null ? None : Optional(RhinoEtoApp.MainWindowForDocument(doc)))
            .Bind(window => window.Traverse(main =>
                from platform in EtoAppearance.Read(main, shaping)
                from inputs in Inputs(Some<Eto.Forms.Control>(main), Some(doc))
                let host = inputs.ToHostAppearance(shaping, Some(platform))
                from solved in IO.lift(Theme.Of(host).Solved(host))
                select solved).As())
            .OnMainThread;

    public static IO<Unit> Applied(Option<Eto.Forms.Control> owner, IO<Unit> apply)
        => Scopes.Owned(
            from scope in IO.env
            let guarded = owner.Match(
                Some: control => IO.lift(() => !control.IsDisposed).Bind(live => when(live, apply).As()),
                None: () => apply)
            from post in MainLoop.Mailbox<Unit, Unit>(_ => guarded)
            let queued = post(unit, unit)
            from themed in Changed.Within(_ => queued, Delivery.Posted)
            from watched in owner.Traverse(control => Watching(control, queued, scope)).As()
            from initial in guarded
            select unit).Map(unit).OnMainThread;

    private static bool ValidScale(float scale) => float.IsFinite(scale) && scale > 0f;

    private static IO<Unit> Watching(Eto.Forms.Control control, IO<Unit> notify, EnvIO scope)
        => from themed in Scopes.Acquired(EtoAppearance.Watch(control, notify))
           from scaleSlot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from releaseScale in Scopes.Released(Scopes.Clear(scaleSlot).Scoped(scope))
           let bindWindow = IO.lift(() => control.IsDisposed ? None : Optional(control as Eto.Forms.Window ?? control.ParentWindow))
               .Bind(window => window.Match(
                   Some: parent => Scopes.Replace(scaleSlot,
                       HostEvent.Of<EventArgs>(handler => parent.LogicalPixelSizeChanged += handler, handler => parent.LogicalPixelSizeChanged -= handler)
                           .Within(_ => notify, Delivery.Posted)).Scoped(scope).Map(unit),
                   None: () => Scopes.Clear(scaleSlot).Scoped(scope)))
           from loaded in HostEvent.Of<EventArgs>(h => control.LoadComplete += h, h => control.LoadComplete -= h)
               .Within(_ => bindWindow >> notify, Delivery.Posted)
           from unloaded in HostEvent.Of<EventArgs>(h => control.UnLoad += h, h => control.UnLoad -= h)
               .Within(_ => Scopes.Clear(scaleSlot).Scoped(scope), Delivery.Posted)
           from initial in bindWindow
           select unit;
}
