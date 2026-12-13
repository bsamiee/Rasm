using System.Numerics;
using IconPacks.Lucide;
using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewStyle : Monoid<ViewStyle> {
    public static ViewStyle Empty { get; } = new();

    public static ViewStyle Unpainted { get; } = new() { Fills = Seq<Material>(), Strokes = Seq<Stroke>() };

    public Option<Seq<Material>> Fills { get; init; }
    public Option<Seq<Stroke>> Strokes { get; init; }
    public Option<ColorValue> Text { get; init; }
    public TextFace Face { get; init; } = TextFace.Empty;
    public Option<Seq<Shadow>> Shadows { get; init; }
    public Option<Seq<Filter>> Filters { get; init; }
    public Option<Seq<ColorValue>> Palette { get; init; }
    public Option<ColorRamp> Scale { get; init; }
    public Option<Shape> Shape { get; init; }
    public HashMap<Interaction, ColorValue> StateLayers { get; init; }
    public Option<SKBlender> Blend { get; init; }
    public Option<TimingCurve> Transition { get; init; }
    public HashMap<StyleState, ViewStyle> States { get; init; }
    public HashMap<StyleRole, ViewStyle> Within { get; init; }
    public HashMap<Metric, float> Metrics { get; init; }

    public ViewStyle Combine(ViewStyle rhs)
        => new() {
            Fills = rhs.Fills | Fills,
            Strokes = rhs.Strokes | Strokes,
            Text = rhs.Text | Text,
            Face = Face.Combine(rhs.Face),
            Shadows = rhs.Shadows | Shadows,
            Filters = rhs.Filters | Filters,
            Palette = rhs.Palette | Palette,
            Scale = rhs.Scale | Scale,
            Shape = rhs.Shape | Shape,
            StateLayers = StateLayers.Union(rhs.StateLayers, Merge: static (_, _, over) => over),
            Blend = rhs.Blend | Blend,
            Transition = rhs.Transition | Transition,
            States = States.Union(rhs.States, Merge: static (_, under, over) => under.Combine(over)),
            Within = Within.Union(rhs.Within, Merge: static (_, under, over) => under.Combine(over)),
            Metrics = Metrics.Union(rhs.Metrics, Merge: static (_, _, over) => over),
        };
}

public sealed record StyleSheet(HashMap<StyleRole, ViewStyle> Styles) : Monoid<StyleSheet> {

    // --- [SCALES]

    internal const float Control = 24f;
    internal const float Corner = 6f;

    // --- [COLORS]

    private static readonly ColorValue s_accent = new ColorValue.Host(Token.AccentColor);
    private static readonly ColorValue s_accentText = new ColorValue.Host(Token.AccentColorText);
    private static readonly ColorValue s_fieldFill = new ColorValue.Host(Token.Field);
    private static readonly ColorValue s_panelFill = Chrome(StyleRole.Panel, Channel.Fill);
    private static readonly ColorValue s_panelText = Chrome(StyleRole.Panel, Channel.Text);
    private static readonly ColorValue s_toolbarFill = Chrome(StyleRole.Toolbar, Channel.Fill);
    private static readonly ColorValue s_chosen = Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Selected);
    private static readonly ColorValue s_clear = Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless);
    private static readonly ColorValue s_focusTint = Chrome(StyleRole.FocusRing, Channel.Stroke);
    private static readonly ColorValue s_inherited = new ColorValue.Current(Channel.Text);
    private static readonly ColorValue s_secondary = s_inherited with { Alpha = new Fraction(0.6f) };
    private static readonly ColorValue s_wellFill = Fixed(Css.Black, 1f);
    private static readonly ColorValue s_wellText = Fixed(Css.White, 0.7f);

    // --- [TRANSITIONS]

    private static readonly Factor s_rest = new(0.001f);
    private static readonly TimingCurve s_eased = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(120), Easing.EaseOut);
    private static readonly TimingCurve s_critical = new TimingCurve.Spring(NodaTime.Duration.FromMilliseconds(500), Factor.Unit, s_rest);
    private static readonly TimingCurve s_underdamped = new TimingCurve.Spring(NodaTime.Duration.FromMilliseconds(500), new Factor(0.85f), s_rest);

    // --- [FACES]

    private static readonly TextFace s_semiBold = new() { Weight = SKFontStyleWeight.SemiBold };

    // --- [MATERIALS]

    private static readonly Material s_shimmer = Material.Drawn.Validated(
        "uniform float2 size; uniform float time; layout(color) uniform half4 base; layout(color) uniform half4 sweep; half4 main(float2 p) { float head = fract(time * 0.8) * 1.6 - 0.3; half a = half(1.0 - smoothstep(0.0, 0.15, abs(p.x / max(size.x, 1.0) - head))); half4 c = mix(base, sweep, a); return half4(c.rgb * c.a, c.a); }",
        colors: HashMap<string, ColorValue>(("base", Chrome(StyleRole.Panel, Channel.Text, 0.12f)), ("sweep", new ColorValue.Host(Token.Highlight)))).ThrowIfFail();
    private static readonly Material s_glow = Material.Drawn.Validated(
        "uniform float2 size; layout(color) uniform half4 base; layout(color) uniform half4 glow; uniform shader grain; half4 main(float2 p) { float2 uv = p / size; float halo = 1.0 - smoothstep(0.0, 1.1, distance(uv, float2(0.15, -0.2))); float noise = float(grain.eval(p).r) - 0.5; half3 rgb = mix(base.rgb, glow.rgb, half(halo) * glow.a) + half3(noise * 0.012); return half4(rgb * base.a, base.a); }",
        colors: HashMap(("base", s_panelFill), ("glow", s_focusTint with { Alpha = new Fraction(0.35f) })),
        children: HashMap(("grain", (Material)new Material.Noise(Frequency: 0.9f, Octaves: 2)))).ThrowIfFail();
    private static readonly Material s_spin = Material.Drawn.Validated(
        "uniform float2 size; uniform float time; layout(color) uniform half4 tint; half4 main(float2 p) { float2 c = p - size * 0.5; float r = min(size.x, size.y) * 0.5; half ring = half(1.0 - smoothstep(r * 0.12, r * 0.12 + 1.0, abs(length(c) - r * 0.72))); half tail = half(fract(atan(c.y, c.x) * 0.15915494 - time)); half a = tint.a * ring * tail; return half4(tint.rgb * a, a); }",
        colors: HashMap(("tint", s_inherited))).ThrowIfFail();
    private static readonly Material s_frost = new Material.Glass(Clear: false, [Filter.Css.Validated(FilterFunction.Blur, 17f).ThrowIfFail(), Filter.Css.Validated(FilterFunction.Saturate, 1.8f).ThrowIfFail()]);

    // --- [STYLES]

    public static StyleSheet Empty { get; } = new(HashMap<StyleRole, ViewStyle>());

    private static readonly Seq<Stroke> s_strokeless = Seq<Stroke>();
    private static readonly Seq<Stroke> s_edged = [new Stroke(new ColorValue.Current(Channel.Stroke))];
    private static readonly Shape s_pill = new Shape.Capsule();
    private static readonly Seq<Shadow> s_contact = [new Shadow(Fixed(Css.Black, 0.2f), Blur: 1f) { Y = 0.5f }];
    private static readonly ViewStyle s_outlined = new() { Fills = Seq<Material>(), Strokes = Seq(new Stroke(s_panelText)), Text = s_panelText };
    private static readonly ViewStyle s_frosted = new() { Fills = Seq(s_frost, new Material.Solid(new ColorValue.Current(Channel.Fill) { Alpha = new Fraction(0.6f) })), Strokes = s_strokeless };
    private static readonly ViewStyle s_flat = new() { Strokes = s_strokeless };
    private static readonly ViewStyle s_hueless = new() { Fills = Solid(Greyed(new ColorValue.Current(Channel.Fill))) };
    private static readonly ViewStyle s_huelessStates = s_hueless with {
        StateLayers = toHashMap(toSeq(Interaction.Items).Choose(static interaction => interaction.Emphasis.Map(_ => (interaction, (ColorValue)Greyed(new ColorValue.Current(Channel.Fill) { Interaction = interaction }))))),
    };
    private static readonly ViewStyle s_wellSelection = new() { Fills = Solid(Fixed(Css.White, 0.39f)), Strokes = s_strokeless };
    private static readonly ViewStyle s_ringed = new() { Strokes = Seq(new Stroke(s_focusTint)) };
    private static readonly ViewStyle s_lined = new() { Strokes = Seq(new Stroke(new ColorValue.Current(Channel.Stroke)) { Cap = SKStrokeCap.Butt }) };
    private static readonly ViewStyle s_raised = ViewStyle.Unpainted with {
        Fills = Solid(new ColorValue.Current(Channel.Fill)),
        Text = s_panelText,
        Shadows = Lifted(1f),
        Transition = s_critical,
        States = HashMap((StyleState.Glass, s_frosted), (StyleState.Dark, new ViewStyle { Shadows = Lifted(2f) })),
    };
    private static readonly ViewStyle s_quiet = ViewStyle.Unpainted with { Text = s_secondary };
    private static readonly HashMap<StyleState, ViewStyle> s_edits = HashMap(
        (StyleState.Modified, new ViewStyle { Text = s_accent }),
        (StyleState.Pending, new ViewStyle { Face = new TextFace { Italic = true } }));
    private static readonly HashMap<StyleState, ViewStyle> s_signaled = Signals(static signal => new ViewStyle { Text = Signal(signal) });

    public static StyleSheet Base { get; } = new(HashMap(
        (StyleRole.Panel, new ViewStyle {
            Strokes = s_strokeless,
            Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f)),
            States = HashMap(
                (StyleState.Glass, s_frosted),
                (StyleState.Drawn, new ViewStyle { Fills = Seq(s_glow), Strokes = s_edged })),
        }),
        (StyleRole.Toolbar, s_flat with {
            Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner)),
            States = HashMap(
                (StyleState.Glass, s_frosted),
                (StyleState.Drawn, new ViewStyle {
                    Fills = Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([new Stop(s_toolbarFill, Fraction.MinValue), new Stop(s_panelFill, Fraction.MaxValue)]), new GradientShape.Linear(90f))),
                    Strokes = s_edged,
                    Shadows = Seq(new Shadow(Fixed(Css.Black, 0.25f), Blur: 1f) { Y = 0.5f }),
                })),
        }),
        (StyleRole.Header, s_flat with { Face = s_semiBold, Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 8f), (Metric.Gap, 6f)) }),
        (StyleRole.Section, s_flat with { Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f), (Metric.Radius, Corner + 2f)) }),
        (StyleRole.TabList, s_flat with { Metrics = HashMap((Metric.Inset, 2f), (Metric.Gap, 2f), (Metric.Radius, Corner + 2f)) }),
        (StyleRole.Tab, s_flat with { Transition = s_eased, Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 10f), (Metric.Gap, 6f)) }),
        (StyleRole.Card, new ViewStyle {
            Metrics = HashMap((Metric.Inset, 12f), (Metric.Gap, 8f), (Metric.Radius, Corner + 2f)),
            States = HashMap((StyleState.Glass, s_frosted), (StyleState.Neutral, s_flat)) + Emphasized(s_ringed),
        }),
        (StyleRole.Dialog, s_raised with { Metrics = HashMap((Metric.Inset, 16f), (Metric.Gap, 12f), (Metric.Radius, Corner * 2f), (Metric.Measure, Control * 18f)) }),
        (StyleRole.Sheet, s_raised with { Metrics = HashMap((Metric.Inset, 12f), (Metric.Gap, 8f), (Metric.Measure, Control * 14f)) }),
        (StyleRole.Hud, s_raised with {
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner + 2f)),
            Within = HashMap((StyleRole.Well, new ViewStyle { Metrics = HashMap((Metric.Extent, Control * 4f)) })),
        }),
        (StyleRole.Popover, s_raised with { Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 4f), (Metric.Radius, Corner + 4f), (Metric.Measure, Control * 24f)) }),
        (StyleRole.Tooltip, s_raised with { Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner - 1f), (Metric.FontSize, 0.85f), (Metric.Measure, Control * 12f)) }),
        (StyleRole.Menu, s_raised with { Metrics = HashMap((Metric.Inset, 4f), (Metric.Radius, Corner)) }),
        (StyleRole.Stack, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Gap, 12f)) }),
        (StyleRole.Scrim, ViewStyle.Unpainted with { Fills = Solid(Fixed(Css.Black, 0.32f)), Transition = s_critical }),
        (StyleRole.Button, new ViewStyle {
            Transition = s_eased,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f), (Metric.Radius, Corner)),
            States = HashMap(
                (StyleState.Borderless, s_flat),
                (StyleState.Neutral, s_flat),
                (StyleState.Default, s_flat),
                (StyleState.Destructive, new ViewStyle { Text = Signal(StyleState.Faulted) })) + s_edits,
        }),
        (StyleRole.Field, new ViewStyle {
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f), (Metric.Radius, Corner), (Metric.Slop, 0f)),
            States = HashMap((StyleState.Borderless, s_flat), (StyleState.Neutral, s_flat)) + s_edits + s_signaled,
            Within = HashMap(
                (StyleRole.Handle, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Extent, 0f)) }),
                (StyleRole.Span, ViewStyle.Unpainted with { Fills = Solid(s_chosen), Metrics = HashMap((Metric.Radius, Corner)) })),
        }),
        (StyleRole.Toggle, new ViewStyle {
            Transition = s_eased,
            StateLayers = StateLayers(s_fieldFill, s_panelText),
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default), (Metric.Radius, Corner - 2f)),
            States = HashMap((StyleState.Selected, s_flat), (StyleState.Mixed, s_flat)),
        }),
        (StyleRole.Switch, s_flat with {
            Transition = s_eased,
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default + 2f), (Metric.Inset, 2f)),
            Within = HashMap((StyleRole.Handle, ViewStyle.Unpainted with {
                Fills = Solid(s_fieldFill),
                Shadows = s_contact,
                Transition = s_underdamped,
                Shape = s_pill,
                Metrics = HashMap((Metric.Extent, Metric.Icon.Default - 2f)),
            })),
        }),
        (StyleRole.Segment, s_flat with {
            Metrics = HashMap((Metric.Inset, 2f), (Metric.Gap, 2f), (Metric.Radius, Corner)),
            Within = HashMap((StyleRole.Button, new ViewStyle {
                Fills = Solid(s_clear),
                Strokes = s_strokeless,
                StateLayers = HashMap<Interaction, ColorValue>(
                    (Interaction.Hover, Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless, interaction: Interaction.Hover)),
                    (Interaction.Pressed, Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless, interaction: Interaction.Pressed))),
                Metrics = HashMap((Metric.Radius, Corner - 2f)),
                States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(s_chosen), Shadows = s_contact })) + s_edits,
            })),
        }),
        (StyleRole.Chip, s_flat with {
            Transition = s_eased,
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, Control - 2f), (Metric.Inset, 8f), (Metric.Gap, 4f)),
            States = HashMap((StyleState.Neutral, s_huelessStates)),
            Within = HashMap((StyleRole.Dismiss, new ViewStyle { Metrics = HashMap((Metric.Icon, Metric.Icon.Default - 4f)) })),
        }),
        (StyleRole.Indicator, s_flat with {
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, 6f)),
            States = Signals(static signal => new ViewStyle { Fills = Solid(Signal(signal)) }),
        }),
        (StyleRole.Divider, s_flat with { Metrics = HashMap((Metric.Extent, 1f)), States = HashMap((StyleState.Neutral, new ViewStyle { Fills = Seq<Material>() })) }),
        (StyleRole.Scrollbar, s_flat with { Shape = s_pill, Metrics = HashMap((Metric.Extent, 4f)) }),
        (StyleRole.Track, new ViewStyle {
            Fills = Seq<Material>(),
            Text = s_panelText,
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, 4f)),
            States = HashMap((StyleState.Busy, new ViewStyle { Fills = Seq(s_shimmer) })),
        }),
        (StyleRole.Span, new ViewStyle {
            Fills = Solid(s_toolbarFill), Strokes = s_strokeless, Text = s_panelText, Metrics = HashMap((Metric.Reach, 4f), (Metric.Radius, 2f)),
        }),
        (StyleRole.Ring, s_outlined with { Metrics = HashMap((Metric.Extent, 12f), (Metric.Reach, 6f)) }),
        (StyleRole.Needle, s_outlined with { Metrics = HashMap((Metric.Stroke, 2f), (Metric.Reach, 6f)) }),
        (StyleRole.Stop, new ViewStyle {
            Fills = Solid(s_panelFill),
            Strokes = Seq(new Stroke(s_panelText)),
            Text = s_panelText,
            Metrics = HashMap((Metric.Extent, 10f), (Metric.Reach, 6f)),
            States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(s_panelText), Text = s_panelFill })),
        }),
        (StyleRole.Handle, new ViewStyle {
            Fills = Solid(s_fieldFill),
            Strokes = Seq(new Stroke(s_panelText)),
            Text = s_panelText,
            StateLayers = StateLayers(s_fieldFill, s_panelText),
            Transition = s_underdamped,
            Metrics = HashMap((Metric.Extent, 8f), (Metric.Reach, 6f)),
            States = HashMap((StyleState.Modified, new ViewStyle { Fills = Solid(s_accent) })),
        }),
        (StyleRole.Spinner, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_accent)),
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default), (Metric.Stroke, 2f)),
            States = HashMap((StyleState.Busy, ViewStyle.Unpainted with { Fills = Seq(s_spin) })),
        }),
        (StyleRole.FocusRing, ViewStyle.Unpainted with { Shadows = Seq(new Shadow(s_focusTint, Blur: 0f) { Spread = 3f }), Transition = s_eased }),
        (StyleRole.Label, new ViewStyle {
            Metrics = HashMap((Metric.FontSize, 0.73f), (Metric.Gap, 4f)),
            States = s_edits + s_signaled,
        }),
        (StyleRole.Title, ViewStyle.Unpainted with { Metrics = HashMap((Metric.FontSize, 1.69f)) }),
        (StyleRole.Headline, ViewStyle.Unpainted with { Face = s_semiBold, Metrics = HashMap((Metric.FontSize, 1f)) }),
        (StyleRole.Caption, s_quiet with { Metrics = HashMap((Metric.FontSize, 0.77f)) }),
        (StyleRole.Placeholder, s_quiet),
        (StyleRole.Code, ViewStyle.Unpainted with { Face = TextFace.Tabular }),
        (StyleRole.OverlayCaption, ViewStyle.Unpainted with { Text = Fixed(Css.White, 1f), Shadows = Seq(new Shadow(Fixed(Css.Black, 0.5f), Blur: 0f) { X = 1f, Y = 1f }) }),
        (StyleRole.Keycap, s_quiet with { Face = TextFace.Tabular }),
        (StyleRole.Badge, ViewStyle.Unpainted with {
            Fills = Solid(s_accent),
            Text = s_accentText,
            Face = s_semiBold.Combine(TextFace.Tabular),
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, 8f), (Metric.Inset, 3f), (Metric.FontSize, 0.77f)),
        }),
        (StyleRole.Mark, ViewStyle.Unpainted with { Face = Marked(StyleState.Warning), States = Signals(static signal => new ViewStyle { Face = Marked(signal) }) }),
        (StyleRole.Emphasis, ViewStyle.Unpainted with { Face = new TextFace { Italic = true } }),
        (StyleRole.Strong, ViewStyle.Unpainted with { Face = s_semiBold }),
        (StyleRole.Link, ViewStyle.Unpainted with { Face = new TextFace { Underline = UnderlineStyle.Gapped } }),
        (StyleRole.Stat, ViewStyle.Unpainted with { Face = s_semiBold.Combine(TextFace.Tabular), Metrics = HashMap((Metric.FontSize, 2.15f)), States = s_signaled }),
        (StyleRole.ListRow, new ViewStyle {
            Strokes = s_strokeless,
            Transition = s_underdamped,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 6f)),
            States = HashMap((StyleState.Neutral, s_huelessStates)) + s_edits + s_signaled,
        }),
        (StyleRole.Cell, s_flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f)),
            States = HashMap((StyleState.Neutral, s_huelessStates)) + s_edits + s_signaled,
        }),
        (StyleRole.Gutter, s_flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 4f), (Metric.FontSize, 0.85f)),
            States = HashMap((StyleState.Selected, new ViewStyle { Text = s_panelText })),
        }),
        (StyleRole.Line, s_flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Extent, Control - 4f), (Metric.Inset, 4f)),
            States = Signals(static signal => new ViewStyle { Fills = Solid(Signal(signal, 0.16f)) }),
        }),
        (StyleRole.Lane, s_flat with {
            Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 4f), (Metric.Gap, 4f)),
            Within = HashMap((StyleRole.Card, new ViewStyle { Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 4f), (Metric.Radius, Corner)) })),
        }),
        (StyleRole.Port, ViewStyle.Unpainted with {
            Fills = Solid(new ColorValue.Data()),
            Strokes = Seq(new Stroke(new ColorValue.Host(Token.Canvas))),
            Shape = s_pill,
            Metrics = HashMap((Metric.Extent, 10f), (Metric.Reach, 4f), (Metric.Stroke, 1.5f)),
            States = Emphasized(s_ringed),
        }),
        (StyleRole.Wire, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(new ColorValue.Data())),
            Metrics = HashMap((Metric.Stroke, 2f), (Metric.Reach, 4f)),
            States = Emphasized(s_ringed with { Metrics = HashMap((Metric.Stroke, 2.5f)) }),
        }),
        (StyleRole.Group, new ViewStyle {
            Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f), (Metric.Radius, Corner + 2f)),
            States = HashMap((StyleState.Neutral, s_flat), (StyleState.Selected, s_ringed)),
        }),
        (StyleRole.Selection, new ViewStyle { States = HashMap((StyleState.Neutral, s_hueless)) }),
        (StyleRole.Grid, s_lined),
        (StyleRole.GridFine, s_lined),
        (StyleRole.Trace, new ViewStyle { Metrics = HashMap((Metric.Stroke, 1.5f)) }),
        (StyleRole.Series, new ViewStyle { Fills = Solid(new ColorValue.Data()), Metrics = HashMap((Metric.Stroke, 1.5f)), States = HashMap((StyleState.Highlighted, s_ringed)) }),
        (StyleRole.Tick, s_quiet with { Face = TextFace.Tabular, Metrics = HashMap((Metric.FontSize, 0.77f), (Metric.Gap, 4f)) }),
        (StyleRole.Legend, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Extent, 10f)) }),
        (StyleRole.Crosshair, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(Chrome(StyleRole.Panel, Channel.Text, 0.5f)) { Cap = SKStrokeCap.Butt }), Metrics = HashMap((Metric.Stroke, 1f)) }),
        (StyleRole.Readout, ViewStyle.Unpainted with {
            Fills = Solid(Chrome(StyleRole.Panel, Channel.Fill, 0.85f)),
            Text = s_panelText,
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Radius, 4f)),
            States = s_signaled,
        }),
        (StyleRole.Icon, ViewStyle.Unpainted with { Fills = Solid(s_inherited) }),
        (StyleRole.Chevron, Glyph(Regular.ChevronRight, s_secondary) with { States = HashMap((StyleState.Selected, new ViewStyle { Metrics = HashMap((Metric.Turn, 90f)) })) }),
        (StyleRole.Checkmark, Glyph(Regular.Check, s_inherited) with {
            Fills = Seq<Material>(),
            States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(s_inherited) }), (StyleState.Mixed, Glyph(Regular.Minus, s_inherited))),
        }),
        (StyleRole.Dismiss, Glyph(Regular.X, s_secondary)),
        (StyleRole.Magnifier, Glyph(Regular.Search, s_secondary)),
        (StyleRole.Add, Glyph(Regular.Plus, s_inherited)),
        (StyleRole.Subtract, Glyph(Regular.Minus, s_inherited)),
        (StyleRole.Overflow, Glyph(Regular.Ellipsis, s_secondary)),
        (StyleRole.Revert, Glyph(Regular.Undo2, s_inherited)),
        (StyleRole.Pin, Glyph(Regular.Pin, s_secondary) with { States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(s_accent) })) }),
        (StyleRole.Visibility, Glyph(Regular.Eye, s_inherited) with { States = HashMap((StyleState.Disabled, Glyph(Regular.EyeOff, s_secondary))) }),
        (StyleRole.Lock, Glyph(Regular.Lock, s_inherited) with { States = HashMap((StyleState.Disabled, Glyph(Regular.LockOpen, s_secondary))) }),
        (StyleRole.Status, Glyph(Regular.Info, s_accent) with {
            States = HashMap((StyleState.Success, Regular.CircleCheck), (StyleState.Warning, Regular.TriangleAlert), (StyleState.Faulted, Regular.CircleX)).Map(static (signal, glyph) => Glyph(glyph, Signal(signal))),
        }),
        (StyleRole.Sorter, Glyph(Regular.ArrowUpDown, s_secondary) with {
            States = HashMap((StyleState.Selected, Glyph(Regular.ArrowUp, s_inherited)), (StyleState.Descending, Glyph(Regular.ArrowUp, s_inherited) with { Metrics = HashMap((Metric.Turn, 180f)) })),
        }),
        (StyleRole.Grip, Glyph(Regular.GripVertical, s_secondary)),
        (StyleRole.Well, new ViewStyle {
            Fills = Solid(s_wellFill),
            Strokes = Seq(new Stroke(Fixed(Css.Black, 0.5f))),
            Text = s_wellText,
            Metrics = HashMap((Metric.Extent, 18f), (Metric.Reach, 6f), (Metric.Inset, 7.2f), (Metric.Gap, 4f), (Metric.Radius, 3f)),
            Within = HashMap(
                (StyleRole.Field, new ViewStyle { Fills = Solid(Fixed(Css.White, 0.16f)), Strokes = Seq(new Stroke(Fixed(Css.White, 0.2f))), Text = s_wellText }),
                (StyleRole.Handle, new ViewStyle {
                    Fills = Solid(s_wellFill),
                    Strokes = Seq(new Stroke(Fixed(Css.White, 0.75f))),
                    Text = s_wellText,
                    StateLayers = StateLayers(s_wellFill, Fixed(Css.White, 1f)),
                    Transition = s_underdamped,
                }),
                (StyleRole.Grid, Ruled(0.2f, 0.4f)),
                (StyleRole.GridFine, Ruled(0.08f, 0.2f)),
                (StyleRole.Trace, new ViewStyle { Fills = Solid(Fixed(Css.White, 0.25f)), Strokes = Seq(new Stroke(Fixed(Css.White, 0.75f))), Blend = Blenders.Plus }),
                (StyleRole.Series, new ViewStyle {
                    Fills = Solid(new ColorValue.Data { Alpha = new Fraction(0.75f) }),
                    Strokes = Seq(new Stroke(new ColorValue.Data())),
                    Blend = Blenders.Plus,
                    States = HashMap((StyleState.Highlighted, s_ringed), (StyleState.DifferentiateWithoutColor, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Data()) {
                            Patterns = [[PathEffect.Dash.Validated([4f, 2f, 1f, 2f]).ThrowIfFail()], [], [PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail()], [PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail()]],
                        }),
                    })),
                }),
                (StyleRole.Selection, s_wellSelection with { States = HashMap((StyleState.Neutral, s_wellSelection)) }),
                (StyleRole.Card, new ViewStyle { Text = s_panelText, Metrics = HashMap((Metric.Inset, 0f), (Metric.Extent, Control)) }),
                (StyleRole.Label, ViewStyle.Unpainted with { Text = s_wellText, Face = TextFace.Tabular })),
        })));

    // --- [MONOID]

    public StyleSheet Combine(StyleSheet rhs) => new(Styles.Union(rhs.Styles, Merge: static (_, under, over) => under.Combine(over)));

    // --- [ROWS]

    private static ColorValue.Host Chrome(StyleRole role, Channel channel, float alpha = 1f, Option<StyleState> state = default, Option<Interaction> interaction = default)
        => new(new Token(role, channel) { State = state, Interaction = interaction }) { Alpha = new Fraction(alpha) };

    private static ColorValue.Fixed Fixed(Unicolour color, float alpha) => new(color) { Alpha = new Fraction(alpha) };

    private static Seq<Material> Solid(ColorValue color) => [new Material.Solid(color)];

    private static ColorValue.Relative Greyed(ColorValue color) => new(color, ColourSpace.Oklch) { Scale = new Vector4(1f, 0f, 1f, 1f) };

    private static ColorValue.Host Signal(StyleState signal, float alpha = 1f) => Chrome(StyleRole.Window, Channel.Text, alpha, signal);

    private static TextFace Marked(StyleState signal) => new() { Background = Signal(signal, 0.4f) };

    private static Seq<Shadow> Lifted(float weight) => [new Shadow(Fixed(Css.Black, 0.12f * weight), Blur: 1f), new Shadow(Fixed(Css.Black, 0.14f * weight), Blur: 4f) { Y = 4f }];

    private static ViewStyle Glyph(string geometry, ColorValue color)
        => ViewStyle.Unpainted with { Shape = new Shape.Icon(IconSet.Lucide, Shape.Outlined.Validated(geometry).ThrowIfFail()), Fills = Solid(color) };

    private static ViewStyle Ruled(float resting, float enhanced)
        => new() {
            Fills = Seq<Material>(),
            Strokes = Seq(new Stroke(Fixed(Css.White, resting)) { Cap = SKStrokeCap.Butt }),
            States = HashMap((StyleState.IncreaseContrast, new ViewStyle { Strokes = Seq(new Stroke(Fixed(Css.White, enhanced)) { Cap = SKStrokeCap.Butt }) })),
        };

    private static HashMap<Interaction, ColorValue> StateLayers(ColorValue from, ColorValue to)
        => toHashMap(toSeq(Interaction.Items).Choose(interaction => interaction.Emphasis.Map(emphasis => (interaction, (ColorValue)new ColorValue.Mixed(from, to, emphasis) { Space = ColourSpace.Rgb }))));

    private static HashMap<StyleState, ViewStyle> Emphasized(ViewStyle style) => HashMap((StyleState.Selected, style), (StyleState.Highlighted, style));

    private static HashMap<StyleState, ViewStyle> Signals(Func<StyleState, ViewStyle> style) => toHashMap(Seq(StyleState.Success, StyleState.Warning, StyleState.Faulted).Map(signal => (signal, style(signal))));
}
