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

public sealed record StyleSheet(HashMap<StyleRole, ViewStyle> Styles) : Monoid<StyleSheet> {

    // --- [SCALES]

    internal const float Control = 24f;
    internal const float Corner = 6f;

    // --- [COLORS]

    private static readonly ColorValue Accent = new ColorValue.Host(Token.AccentColor);
    private static readonly ColorValue AccentText = new ColorValue.Host(Token.AccentColorText);
    private static readonly ColorValue FieldFill = new ColorValue.Host(Token.Field);
    private static readonly ColorValue PanelFill = Chrome(StyleRole.Panel, Channel.Fill);
    private static readonly ColorValue PanelText = Chrome(StyleRole.Panel, Channel.Text);
    private static readonly ColorValue ToolbarFill = Chrome(StyleRole.Toolbar, Channel.Fill);
    private static readonly ColorValue Chosen = Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Selected);
    private static readonly ColorValue Clear = Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless);
    private static readonly ColorValue FocusTint = Chrome(StyleRole.FocusRing, Channel.Stroke);
    private static readonly ColorValue Inherited = new ColorValue.Current(Channel.Text);
    private static readonly ColorValue Secondary = Inherited with { Alpha = new Fraction(0.6f) };
    private static readonly ColorValue WellFill = Fixed(Css.Black, 1f);
    private static readonly ColorValue WellText = Fixed(Css.White, 0.7f);

    // --- [TRANSITIONS]

    private static readonly Factor Rest = new(0.001f);
    private static readonly TimingCurve Eased = new TimingCurve.Eased(Duration.FromMilliseconds(120), Easing.EaseOut);
    private static readonly TimingCurve Critical = new TimingCurve.Spring(Duration.FromMilliseconds(500), Factor.Unit, Rest);
    private static readonly TimingCurve Underdamped = new TimingCurve.Spring(Duration.FromMilliseconds(500), new Factor(0.85f), Rest);

    // --- [FACES]

    private static readonly TextFace SemiBold = new() { Weight = SKFontStyleWeight.SemiBold };

    // --- [MATERIALS]

    private static readonly Material Shimmer = Material.Drawn.Validated(
        "uniform float2 size; uniform float time; layout(color) uniform half4 base; layout(color) uniform half4 sweep; half4 main(float2 p) { float head = fract(time * 0.8) * 1.6 - 0.3; half a = half(1.0 - smoothstep(0.0, 0.15, abs(p.x / max(size.x, 1.0) - head))); half4 c = mix(base, sweep, a); return half4(c.rgb * c.a, c.a); }",
        colors: HashMap<string, ColorValue>(("base", Chrome(StyleRole.Panel, Channel.Text, 0.12f)), ("sweep", new ColorValue.Host(Token.Highlight)))).ThrowIfFail();
    private static readonly Material Glow = Material.Drawn.Validated(
        "uniform float2 size; layout(color) uniform half4 base; layout(color) uniform half4 glow; uniform shader grain; half4 main(float2 p) { float2 uv = p / size; float halo = 1.0 - smoothstep(0.0, 1.1, distance(uv, float2(0.15, -0.2))); float noise = float(grain.eval(p).r) - 0.5; half3 rgb = mix(base.rgb, glow.rgb, half(halo) * glow.a) + half3(noise * 0.012); return half4(rgb * base.a, base.a); }",
        colors: HashMap(("base", PanelFill), ("glow", FocusTint with { Alpha = new Fraction(0.35f) })),
        children: HashMap(("grain", (Material)new Material.Noise(Frequency: 0.9f, Octaves: 2)))).ThrowIfFail();
    private static readonly Material Spin = Material.Drawn.Validated(
        "uniform float2 size; uniform float time; layout(color) uniform half4 tint; half4 main(float2 p) { float2 c = p - size * 0.5; float r = min(size.x, size.y) * 0.5; half ring = half(1.0 - smoothstep(r * 0.12, r * 0.12 + 1.0, abs(length(c) - r * 0.72))); half tail = half(fract(atan(c.y, c.x) * 0.15915494 - time)); half a = tint.a * ring * tail; return half4(tint.rgb * a, a); }",
        colors: HashMap(("tint", Inherited))).ThrowIfFail();
    private static readonly Material Frost = new Material.Glass(Clear: false, [Filter.Css.Validated(FilterFunction.Blur, 17f).ThrowIfFail(), Filter.Css.Validated(FilterFunction.Saturate, 1.8f).ThrowIfFail()]);

    // --- [STYLES]

    public static StyleSheet Empty { get; } = new(HashMap<StyleRole, ViewStyle>());

    private static readonly Seq<Stroke> Strokeless = Seq<Stroke>();
    private static readonly Seq<Stroke> Edged = [new Stroke(new ColorValue.Current(Channel.Stroke))];
    private static readonly Shape Pill = new Shape.Capsule();
    private static readonly Seq<Shadow> Contact = [new Shadow(Fixed(Css.Black, 0.2f), Blur: 1f) { Y = 0.5f }];
    private static readonly ViewStyle Outlined = new() { Fills = Seq<Material>(), Strokes = Seq(new Stroke(PanelText)), Text = PanelText };
    private static readonly ViewStyle Frosted = new() { Fills = Seq(Frost, new Material.Solid(new ColorValue.Current(Channel.Fill) { Alpha = new Fraction(0.6f) })), Strokes = Strokeless };
    private static readonly ViewStyle Flat = new() { Strokes = Strokeless };
    private static readonly ViewStyle Hueless = new() { Fills = Solid(Greyed(new ColorValue.Current(Channel.Fill))) };
    private static readonly ViewStyle HuelessStates = Hueless with {
        StateLayers = toHashMap(toSeq(Interaction.Items).Choose(static interaction => interaction.Emphasis.Map(_ => (interaction, (ColorValue)Greyed(new ColorValue.Current(Channel.Fill) { Interaction = interaction }))))),
    };
    private static readonly ViewStyle WellSelection = new() { Fills = Solid(Fixed(Css.White, 0.39f)), Strokes = Strokeless };
    private static readonly ViewStyle Ringed = new() { Strokes = Seq(new Stroke(FocusTint)) };
    private static readonly ViewStyle Lined = new() { Strokes = Seq(new Stroke(new ColorValue.Current(Channel.Stroke)) { Cap = SKStrokeCap.Butt }) };
    private static readonly ViewStyle Raised = ViewStyle.Unpainted with {
        Fills = Solid(new ColorValue.Current(Channel.Fill)),
        Text = PanelText,
        Shadows = Lifted(1f),
        Transition = Critical,
        States = HashMap((StyleState.Glass, Frosted), (StyleState.Dark, new ViewStyle { Shadows = Lifted(2f) })),
    };
    private static readonly ViewStyle Quiet = ViewStyle.Unpainted with { Text = Secondary };
    private static readonly HashMap<StyleState, ViewStyle> Edits = HashMap(
        (StyleState.Modified, new ViewStyle { Text = Accent }),
        (StyleState.Pending, new ViewStyle { Face = new TextFace { Italic = true } }));
    private static readonly HashMap<StyleState, ViewStyle> Signaled = Signals(static signal => new ViewStyle { Text = Signal(signal) });

    public static StyleSheet Base { get; } = new(HashMap(
        (StyleRole.Panel, new ViewStyle {
            Strokes = Strokeless,
            Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f)),
            States = HashMap(
                (StyleState.Glass, Frosted),
                (StyleState.Drawn, new ViewStyle { Fills = Seq(Glow), Strokes = Edged })),
        }),
        (StyleRole.Toolbar, Flat with {
            Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner)),
            States = HashMap(
                (StyleState.Glass, Frosted),
                (StyleState.Drawn, new ViewStyle {
                    Fills = Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([new Stop(ToolbarFill, Fraction.MinValue), new Stop(PanelFill, Fraction.MaxValue)]), new GradientShape.Linear(90f))),
                    Strokes = Edged,
                    Shadows = Seq(new Shadow(Fixed(Css.Black, 0.25f), Blur: 1f) { Y = 0.5f }),
                })),
        }),
        (StyleRole.Header, Flat with { Face = SemiBold, Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 8f), (Metric.Gap, 6f)) }),
        (StyleRole.Section, Flat with { Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f), (Metric.Radius, Corner + 2f)) }),
        (StyleRole.TabList, Flat with { Metrics = HashMap((Metric.Inset, 2f), (Metric.Gap, 2f), (Metric.Radius, Corner + 2f)) }),
        (StyleRole.Tab, Flat with { Transition = Eased, Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 10f), (Metric.Gap, 6f)) }),
        (StyleRole.Card, new ViewStyle {
            Metrics = HashMap((Metric.Inset, 12f), (Metric.Gap, 8f), (Metric.Radius, Corner + 2f)),
            States = HashMap((StyleState.Glass, Frosted), (StyleState.Neutral, Flat)) + Emphasized(Ringed),
        }),
        (StyleRole.Dialog, Raised with { Metrics = HashMap((Metric.Inset, 16f), (Metric.Gap, 12f), (Metric.Radius, Corner * 2f), (Metric.Measure, Control * 18f)) }),
        (StyleRole.Sheet, Raised with { Metrics = HashMap((Metric.Inset, 12f), (Metric.Gap, 8f), (Metric.Measure, Control * 14f)) }),
        (StyleRole.Hud, Raised with {
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner + 2f)),
            Within = HashMap((StyleRole.Well, new ViewStyle { Metrics = HashMap((Metric.Extent, Control * 4f)) })),
        }),
        (StyleRole.Popover, Raised with { Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 4f), (Metric.Radius, Corner + 4f), (Metric.Measure, Control * 24f)) }),
        (StyleRole.Tooltip, Raised with { Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 2f), (Metric.Radius, Corner - 1f), (Metric.FontSize, 0.85f), (Metric.Measure, Control * 12f)) }),
        (StyleRole.Menu, Raised with { Metrics = HashMap((Metric.Inset, 4f), (Metric.Radius, Corner)) }),
        (StyleRole.Stack, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Gap, 12f)) }),
        (StyleRole.Scrim, ViewStyle.Unpainted with { Fills = Solid(Fixed(Css.Black, 0.32f)), Transition = Critical }),
        (StyleRole.Button, new ViewStyle {
            Transition = Eased,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f), (Metric.Radius, Corner)),
            States = HashMap(
                (StyleState.Borderless, Flat),
                (StyleState.Neutral, Flat),
                (StyleState.Default, Flat),
                (StyleState.Destructive, new ViewStyle { Text = Signal(StyleState.Faulted) })) + Edits,
        }),
        (StyleRole.Field, new ViewStyle {
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f), (Metric.Radius, Corner), (Metric.Slop, 0f)),
            States = HashMap((StyleState.Borderless, Flat), (StyleState.Neutral, Flat)) + Edits + Signaled,
            Within = HashMap(
                (StyleRole.Handle, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Extent, 0f)) }),
                (StyleRole.Span, ViewStyle.Unpainted with { Fills = Solid(Chosen), Metrics = HashMap((Metric.Radius, Corner)) })),
        }),
        (StyleRole.Toggle, new ViewStyle {
            Transition = Eased,
            StateLayers = StateLayers(FieldFill, PanelText),
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default), (Metric.Radius, Corner - 2f)),
            States = HashMap((StyleState.Selected, Flat), (StyleState.Mixed, Flat)),
        }),
        (StyleRole.Switch, Flat with {
            Transition = Eased,
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default + 2f), (Metric.Inset, 2f)),
            Within = HashMap((StyleRole.Handle, ViewStyle.Unpainted with {
                Fills = Solid(FieldFill),
                Shadows = Contact,
                Transition = Underdamped,
                Shape = Pill,
                Metrics = HashMap((Metric.Extent, Metric.Icon.Default - 2f)),
            })),
        }),
        (StyleRole.Segment, Flat with {
            Metrics = HashMap((Metric.Inset, 2f), (Metric.Gap, 2f), (Metric.Radius, Corner)),
            Within = HashMap((StyleRole.Button, new ViewStyle {
                Fills = Solid(Clear),
                Strokes = Strokeless,
                StateLayers = HashMap<Interaction, ColorValue>(
                    (Interaction.Hover, Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless, interaction: Interaction.Hover)),
                    (Interaction.Pressed, Chrome(StyleRole.Button, Channel.Fill, state: StyleState.Borderless, interaction: Interaction.Pressed))),
                Metrics = HashMap((Metric.Radius, Corner - 2f)),
                States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(Chosen), Shadows = Contact })) + Edits,
            })),
        }),
        (StyleRole.Chip, Flat with {
            Transition = Eased,
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, Control - 2f), (Metric.Inset, 8f), (Metric.Gap, 4f)),
            States = HashMap((StyleState.Neutral, HuelessStates)),
            Within = HashMap((StyleRole.Dismiss, new ViewStyle { Metrics = HashMap((Metric.Icon, Metric.Icon.Default - 4f)) })),
        }),
        (StyleRole.Indicator, Flat with {
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, 6f)),
            States = Signals(static signal => new ViewStyle { Fills = Solid(Signal(signal)) }),
        }),
        (StyleRole.Divider, Flat with { Metrics = HashMap((Metric.Extent, 1f)), States = HashMap((StyleState.Neutral, new ViewStyle { Fills = Seq<Material>() })) }),
        (StyleRole.Scrollbar, Flat with { Shape = Pill, Metrics = HashMap((Metric.Extent, 4f)) }),
        (StyleRole.Track, new ViewStyle {
            Fills = Seq<Material>(),
            Text = PanelText,
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, 4f)),
            States = HashMap((StyleState.Busy, new ViewStyle { Fills = Seq(Shimmer) })),
        }),
        (StyleRole.Span, new ViewStyle {
            Fills = Solid(ToolbarFill), Strokes = Strokeless, Text = PanelText, Metrics = HashMap((Metric.Reach, 4f), (Metric.Radius, 2f)),
        }),
        (StyleRole.Ring, Outlined with { Metrics = HashMap((Metric.Extent, 12f), (Metric.Reach, 6f)) }),
        (StyleRole.Needle, Outlined with { Metrics = HashMap((Metric.Stroke, 2f), (Metric.Reach, 6f)) }),
        (StyleRole.Stop, new ViewStyle {
            Fills = Solid(PanelFill),
            Strokes = Seq(new Stroke(PanelText)),
            Text = PanelText,
            Metrics = HashMap((Metric.Extent, 10f), (Metric.Reach, 6f)),
            States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(PanelText), Text = PanelFill })),
        }),
        (StyleRole.Handle, new ViewStyle {
            Fills = Solid(FieldFill),
            Strokes = Seq(new Stroke(PanelText)),
            Text = PanelText,
            StateLayers = StateLayers(FieldFill, PanelText),
            Transition = Underdamped,
            Metrics = HashMap((Metric.Extent, 8f), (Metric.Reach, 6f)),
            States = HashMap((StyleState.Modified, new ViewStyle { Fills = Solid(Accent) })),
        }),
        (StyleRole.Spinner, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(Accent)),
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, Metric.Icon.Default), (Metric.Stroke, 2f)),
            States = HashMap((StyleState.Busy, ViewStyle.Unpainted with { Fills = Seq(Spin) })),
        }),
        (StyleRole.FocusRing, ViewStyle.Unpainted with { Shadows = Seq(new Shadow(FocusTint, Blur: 0f) { Spread = 3f }), Transition = Eased }),
        (StyleRole.Label, new ViewStyle {
            Metrics = HashMap((Metric.FontSize, 0.73f), (Metric.Gap, 4f)),
            States = Edits + Signaled,
        }),
        (StyleRole.Title, ViewStyle.Unpainted with { Metrics = HashMap((Metric.FontSize, 1.69f)) }),
        (StyleRole.Headline, ViewStyle.Unpainted with { Face = SemiBold, Metrics = HashMap((Metric.FontSize, 1f)) }),
        (StyleRole.Caption, Quiet with { Metrics = HashMap((Metric.FontSize, 0.77f)) }),
        (StyleRole.Placeholder, Quiet),
        (StyleRole.Code, ViewStyle.Unpainted with { Face = TextFace.Tabular }),
        (StyleRole.OverlayCaption, ViewStyle.Unpainted with { Text = Fixed(Css.White, 1f), Shadows = Seq(new Shadow(Fixed(Css.Black, 0.5f), Blur: 0f) { X = 1f, Y = 1f }) }),
        (StyleRole.Keycap, Quiet with { Face = TextFace.Tabular }),
        (StyleRole.Badge, ViewStyle.Unpainted with {
            Fills = Solid(Accent),
            Text = AccentText,
            Face = SemiBold.Combine(TextFace.Tabular),
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, 8f), (Metric.Inset, 3f), (Metric.FontSize, 0.77f)),
        }),
        (StyleRole.Mark, ViewStyle.Unpainted with { Face = Marked(StyleState.Warning), States = Signals(static signal => new ViewStyle { Face = Marked(signal) }) }),
        (StyleRole.Emphasis, ViewStyle.Unpainted with { Face = new TextFace { Italic = true } }),
        (StyleRole.Strong, ViewStyle.Unpainted with { Face = SemiBold }),
        (StyleRole.Link, ViewStyle.Unpainted with { Text = Accent, Face = new TextFace { Underline = UnderlineStyle.Gapped } }),
        (StyleRole.Stat, ViewStyle.Unpainted with { Face = SemiBold.Combine(TextFace.Tabular), Metrics = HashMap((Metric.FontSize, 2.15f)), States = Signaled }),
        (StyleRole.ListRow, new ViewStyle {
            Strokes = Strokeless,
            Transition = Underdamped,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 6f)),
            States = HashMap((StyleState.Neutral, HuelessStates)) + Edits + Signaled,
        }),
        (StyleRole.Cell, Flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Extent, Control), (Metric.Inset, 6f), (Metric.Gap, 4f)),
            States = HashMap((StyleState.Neutral, HuelessStates)) + Edits + Signaled,
        }),
        (StyleRole.Gutter, Flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 4f), (Metric.FontSize, 0.85f)),
            States = HashMap((StyleState.Selected, new ViewStyle { Text = PanelText })),
        }),
        (StyleRole.Line, Flat with {
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Extent, Control - 4f), (Metric.Inset, 4f)),
            States = Signals(static signal => new ViewStyle { Fills = Solid(Signal(signal, 0.16f)) }),
        }),
        (StyleRole.Lane, Flat with {
            Metrics = HashMap((Metric.Extent, Control + 4f), (Metric.Inset, 4f), (Metric.Gap, 4f)),
            Within = HashMap((StyleRole.Card, new ViewStyle { Metrics = HashMap((Metric.Inset, 4f), (Metric.Gap, 4f), (Metric.Radius, Corner)) })),
        }),
        (StyleRole.Port, ViewStyle.Unpainted with {
            Fills = Solid(new ColorValue.Data()),
            Strokes = Seq(new Stroke(new ColorValue.Host(Token.Canvas))),
            Shape = Pill,
            Metrics = HashMap((Metric.Extent, 10f), (Metric.Reach, 4f), (Metric.Stroke, 1.5f)),
            States = Emphasized(Ringed),
        }),
        (StyleRole.Wire, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(new ColorValue.Data())),
            Metrics = HashMap((Metric.Stroke, 2f), (Metric.Reach, 4f)),
            States = Emphasized(Ringed with { Metrics = HashMap((Metric.Stroke, 2.5f)) }),
        }),
        (StyleRole.Group, new ViewStyle {
            Metrics = HashMap((Metric.Inset, 8f), (Metric.Gap, 6f), (Metric.Radius, Corner + 2f)),
            States = HashMap((StyleState.Neutral, Flat), (StyleState.Selected, Ringed)),
        }),
        (StyleRole.Selection, new ViewStyle { States = HashMap((StyleState.Neutral, Hueless)) }),
        (StyleRole.Grid, Lined),
        (StyleRole.GridFine, Lined),
        (StyleRole.Trace, new ViewStyle { Metrics = HashMap((Metric.Stroke, 1.5f)) }),
        (StyleRole.Series, new ViewStyle { Fills = Solid(new ColorValue.Data()), Metrics = HashMap((Metric.Stroke, 1.5f)), States = HashMap((StyleState.Highlighted, Ringed)) }),
        (StyleRole.Tick, Quiet with { Face = TextFace.Tabular, Metrics = HashMap((Metric.FontSize, 0.77f), (Metric.Gap, 4f)) }),
        (StyleRole.Legend, ViewStyle.Unpainted with { Metrics = HashMap((Metric.Extent, 10f)) }),
        (StyleRole.Crosshair, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(Chrome(StyleRole.Panel, Channel.Text, 0.5f)) { Cap = SKStrokeCap.Butt }), Metrics = HashMap((Metric.Stroke, 1f)) }),
        (StyleRole.Readout, ViewStyle.Unpainted with {
            Fills = Solid(Chrome(StyleRole.Panel, Channel.Fill, 0.85f)),
            Text = PanelText,
            Face = TextFace.Tabular,
            Metrics = HashMap((Metric.Inset, 4f), (Metric.Radius, 4f)),
            States = Signaled,
        }),
        (StyleRole.Icon, ViewStyle.Unpainted with { Fills = Solid(Inherited) }),
        (StyleRole.Chevron, Glyph(Regular.ChevronRight, Secondary) with { States = HashMap((StyleState.Selected, new ViewStyle { Metrics = HashMap((Metric.Turn, 90f)) })) }),
        (StyleRole.Checkmark, Glyph(Regular.Check, Inherited) with {
            Fills = Seq<Material>(),
            States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(Inherited) }), (StyleState.Mixed, Glyph(Regular.Minus, Inherited))),
        }),
        (StyleRole.Dismiss, Glyph(Regular.X, Secondary)),
        (StyleRole.Magnifier, Glyph(Regular.Search, Secondary)),
        (StyleRole.Add, Glyph(Regular.Plus, Inherited)),
        (StyleRole.Subtract, Glyph(Regular.Minus, Inherited)),
        (StyleRole.Overflow, Glyph(Regular.Ellipsis, Secondary)),
        (StyleRole.Revert, Glyph(Regular.Undo2, Inherited)),
        (StyleRole.Pin, Glyph(Regular.Pin, Secondary) with { States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid(Accent) })) }),
        (StyleRole.Visibility, Glyph(Regular.Eye, Inherited) with { States = HashMap((StyleState.Disabled, Glyph(Regular.EyeOff, Secondary))) }),
        (StyleRole.Lock, Glyph(Regular.Lock, Inherited) with { States = HashMap((StyleState.Disabled, Glyph(Regular.LockOpen, Secondary))) }),
        (StyleRole.Status, Glyph(Regular.Info, Accent) with {
            States = HashMap((StyleState.Success, Regular.CircleCheck), (StyleState.Warning, Regular.TriangleAlert), (StyleState.Faulted, Regular.CircleX)).Map(static (signal, glyph) => Glyph(glyph, Signal(signal))),
        }),
        (StyleRole.Sorter, Glyph(Regular.ArrowUpDown, Secondary) with {
            States = HashMap((StyleState.Selected, Glyph(Regular.ArrowUp, Inherited)), (StyleState.Descending, Glyph(Regular.ArrowUp, Inherited) with { Metrics = HashMap((Metric.Turn, 180f)) })),
        }),
        (StyleRole.Grip, Glyph(Regular.GripVertical, Secondary)),
        (StyleRole.Well, new ViewStyle {
            Fills = Solid(WellFill),
            Strokes = Seq(new Stroke(Fixed(Css.Black, 0.5f))),
            Text = WellText,
            Metrics = HashMap((Metric.Extent, 18f), (Metric.Reach, 6f), (Metric.Inset, 7.2f), (Metric.Gap, 4f), (Metric.Radius, 3f)),
            Within = HashMap(
                (StyleRole.Field, new ViewStyle { Fills = Solid(Fixed(Css.White, 0.16f)), Strokes = Seq(new Stroke(Fixed(Css.White, 0.2f))), Text = WellText }),
                (StyleRole.Handle, new ViewStyle {
                    Fills = Solid(WellFill),
                    Strokes = Seq(new Stroke(Fixed(Css.White, 0.75f))),
                    Text = WellText,
                    StateLayers = StateLayers(WellFill, Fixed(Css.White, 1f)),
                    Transition = Underdamped,
                }),
                (StyleRole.Grid, Ruled(0.2f, 0.4f)),
                (StyleRole.GridFine, Ruled(0.08f, 0.2f)),
                (StyleRole.Trace, new ViewStyle { Fills = Solid(Fixed(Css.White, 0.25f)), Strokes = Seq(new Stroke(Fixed(Css.White, 0.75f))), Blend = Blenders.Plus }),
                (StyleRole.Series, new ViewStyle {
                    Fills = Solid(new ColorValue.Data { Alpha = new Fraction(0.75f) }),
                    Strokes = Seq(new Stroke(new ColorValue.Data())),
                    Blend = Blenders.Plus,
                    States = HashMap((StyleState.Highlighted, Ringed), (StyleState.DifferentiateWithoutColor, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Data()) {
                            Patterns = [[PathEffect.Dash.Validated([4f, 2f, 1f, 2f]).ThrowIfFail()], [], [PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail()], [PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail()]],
                        }),
                    })),
                }),
                (StyleRole.Selection, WellSelection with { States = HashMap((StyleState.Neutral, WellSelection)) }),
                (StyleRole.Card, new ViewStyle { Text = PanelText, Metrics = HashMap((Metric.Inset, 0f), (Metric.Extent, Control)) }),
                (StyleRole.Label, ViewStyle.Unpainted with { Text = WellText, Face = TextFace.Tabular })),
        })));

    // --- [MONOID]

    public StyleSheet Combine(StyleSheet rhs) => new(Styles.Union(rhs.Styles, Merge: static (_, under, over) => under.Combine(over)));

    // --- [ROWS]

    private static ColorValue.Host Chrome(StyleRole role, Channel channel, float alpha = 1f, Option<StyleState> state = default, Option<Interaction> interaction = default) =>
        new(new Token(role, channel) { State = state, Interaction = interaction }) { Alpha = new Fraction(alpha) };

    private static ColorValue.Fixed Fixed(Unicolour color, float alpha) => new(color) { Alpha = new Fraction(alpha) };

    private static Seq<Material> Solid(ColorValue color) => [new Material.Solid(color)];

    private static ColorValue.Relative Greyed(ColorValue color) => new(color, ColourSpace.Oklch) { Scale = new Vector4(1f, 0f, 1f, 1f) };

    private static ColorValue.Host Signal(StyleState signal, float alpha = 1f) => Chrome(StyleRole.Window, Channel.Text, alpha, signal);

    private static TextFace Marked(StyleState signal) => new() { Background = Signal(signal, 0.4f) };

    private static Seq<Shadow> Lifted(float weight) => [new Shadow(Fixed(Css.Black, 0.12f * weight), Blur: 1f), new Shadow(Fixed(Css.Black, 0.14f * weight), Blur: 4f) { Y = 4f }];

    private static ViewStyle Glyph(string geometry, ColorValue color) =>
        ViewStyle.Unpainted with { Shape = new Shape.Icon(IconSet.Lucide, Shape.Outlined.Validated(geometry).ThrowIfFail()), Fills = Solid(color) };

    private static ViewStyle Ruled(float resting, float enhanced) =>
        new() {
            Fills = Seq<Material>(),
            Strokes = Seq(new Stroke(Fixed(Css.White, resting)) { Cap = SKStrokeCap.Butt }),
            States = HashMap((StyleState.IncreaseContrast, new ViewStyle { Strokes = Seq(new Stroke(Fixed(Css.White, enhanced)) { Cap = SKStrokeCap.Butt }) })),
        };

    private static HashMap<Interaction, ColorValue> StateLayers(ColorValue from, ColorValue to) =>
        toHashMap(toSeq(Interaction.Items).Choose(interaction => interaction.Emphasis.Map(emphasis => (interaction, (ColorValue)new ColorValue.Mixed(from, to, emphasis) { Space = ColourSpace.Rgb }))));

    private static HashMap<StyleState, ViewStyle> Emphasized(ViewStyle style) => HashMap((StyleState.Selected, style), (StyleState.Highlighted, style));

    private static HashMap<StyleState, ViewStyle> Signals(Func<StyleState, ViewStyle> style) => toHashMap(Seq(StyleState.Success, StyleState.Warning, StyleState.Faulted).Map(signal => (signal, style(signal))));
}
