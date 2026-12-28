using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using IconPacks.Lucide;
using Rasm.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StyleSheet(HashMap<StyleRole, ViewStyle> Styles) : Monoid<StyleSheet> {
    private static readonly ConditionalWeakTable<StyleSheet, ConditionalWeakTable<StyleRole, ViewStyle>> s_prepared = [];
    private static readonly ConditionalWeakTable<StyleSheet, ConditionalWeakTable<StyleSheet, StyleSheet>> s_combined = [];

    // --- [TOKENS]

    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_strong = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_soft = new ColorValue.Ink(Ink.Soft);
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);
    private static readonly ColorValue s_fill = new ColorValue.Fill();
    private static readonly ColorValue s_pressed = new ColorValue.Fill(StyleState.Pressed);
    private static readonly ColorValue s_accent = new ColorValue.Hue(HueRole.Accent);
    private static readonly ColorValue s_changed = new ColorValue.Hue(HueRole.Changed);
    private static readonly ColorValue s_warning = new ColorValue.Hue(HueRole.Warning);
    private static readonly ColorValue s_failed = new ColorValue.Hue(HueRole.Failed);
    private static readonly ColorValue s_inherited = new ColorValue.Current(ContextColor.Text);
    private static readonly ColorValue s_data = new ColorValue.Data();
    private static readonly ColorValue.Relative s_dark = new(s_ground, ColourSpace.Oklch) { Scale = Vector256.Create(0d, 1d, 1d, 0d), Offset = Vector256.Create(0d, 0d, 0d, 1d) };
    private static readonly ColorValue.Relative s_light = s_dark with { Offset = Vector256.Create(1d, 0d, 0d, 1d) };
    private static readonly ColorValue s_wellText = s_light with { Alpha = Fraction.Create(0.7f) };

    // --- [LENGTHS]

    private static readonly StyleLength s_none = new();
    private static readonly StyleLength s_control = new() { Controls = 1f };
    private static readonly StyleLength s_tall = new() { Controls = 7f / 6f };
    private static readonly StyleLength s_halfRow = new() { Gaps = [(Gap.Row, 0.5f)] };
    private static readonly HashMap<LengthProperty, StyleLength> s_controlLengths = [(LengthProperty.Extent, s_control), (LengthProperty.Inset, Gap.Cell), (LengthProperty.Gap, Gap.Row)];
    private static readonly HashMap<LengthProperty, StyleLength> s_sectionLengths = [(LengthProperty.Inset, Gap.Inner), (LengthProperty.Gap, Gap.Cell)];

    // --- [FACES]

    private static readonly TextStyle s_semiBold = new() { Weight = (int)SKFontStyleWeight.SemiBold };
    private static readonly TextStyle s_italic = new() { Italic = true };

    // --- [STYLES]

    private static readonly Paint s_shimmer = Paint.Effect.Validated(
        """
        uniform float2 size;
        uniform float time;
        layout(color) uniform half4 base;
        layout(color) uniform half4 sweep;
        half4 main(float2 p) {
            float head = fract(time * 0.8) * 1.6 - 0.3;
            half a = half(1.0 - smoothstep(0.0, 0.15, abs(p.x / max(size.x, 1.0) - head)));
            return mix(half4(base.rgb * base.a, base.a), half4(sweep.rgb * sweep.a, sweep.a), a);
        }
        """,
        colors: HashMap(("base", s_strong with { Alpha = Fraction.Create(0.12f) }), ("sweep", s_accent))).ThrowIfFail();

    private static readonly Shape s_pill = new Shape.Capsule();
    private static readonly ViewStyle s_ringed = Stroked(s_accent);
    private static readonly ViewStyle s_chosen = ViewStyle.Contrasting(s_accent);
    private static readonly ViewStyle s_inked = ViewStyle.Contrasting(s_strong);
    private static readonly ViewStyle s_outlined = ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_strong)), Text = s_strong };
    private static readonly ViewStyle s_unstroked = new() { Strokes = Seq<Stroke>() };
    private static readonly HashMap<StyleState, ViewStyle> s_bounded = [(StyleState.MoreContrast, Stroked(s_mark))];
    private static readonly HashMap<StyleState, ViewStyle> s_unbounded = [(StyleState.MoreContrast, s_unstroked)];
    private static readonly ViewStyle s_floating = ViewStyle.Unpainted with { States = s_bounded };
    private static readonly ViewStyle s_nested = Filled(s_fill);
    private static readonly ViewStyle s_quiet = ViewStyle.Unpainted with { Text = s_soft };
    private static readonly HashMap<StyleState, ViewStyle> s_tones = [(StyleState.Hovered, s_nested), (StyleState.Pressed, s_nested), (StyleState.Dragged, s_nested)];
    private static readonly ViewStyle s_borderless = new() { Fills = Seq<Paint>(), States = s_tones + s_unbounded };
    private static readonly ViewStyle s_busy = new() { Fills = Seq(new Paint.Solid(s_fill), s_shimmer), States = [(StyleState.LessMotion, Filled(s_pressed))] };
    private static readonly HashMap<StyleState, ViewStyle> s_edits = [(StyleState.Changed, Texted(s_changed)), (StyleState.Pending, new ViewStyle { TextStyle = s_italic })];
    private static readonly HashMap<StyleState, ViewStyle> s_signaled = Signals(Texted);
    private static readonly HashMap<StyleState, ViewStyle> s_picked = [(StyleState.Chosen, s_chosen),
        (StyleState.Inactive, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_pressed), Text = s_strong })] })];
    private static readonly ViewStyle s_chosenInked = new() { States = [(StyleState.Chosen, s_inked)] };
    private static readonly ViewStyle s_refused = new() { Text = s_failed, Strokes = Seq(new Stroke(s_failed)) };
    private static readonly ViewStyle s_visible = new() { Opacity = Fraction.MaxValue };
    private static readonly ViewStyle s_acting = new() { Within = [(StyleRole.Actions, s_visible), (StyleRole.Chevron, s_visible)] };
    private static readonly HashMap<StyleState, ViewStyle> s_reached = [(StyleState.HoverWithin, s_acting), (StyleState.FocusWithin, s_acting)];

    // --- [SHEETS]

    public static StyleSheet Empty { get; } = new([]);

    public static StyleSheet Base { get; } = new([
        (StyleRole.Window, Filled(s_ground)),
        (StyleRole.Accent, s_chosen),
        (StyleRole.Panel, new ViewStyle { Lengths = [(LengthProperty.Inset, Gap.Inset)], Within = [(StyleRole.Card, s_nested)] }),
        (StyleRole.Toolbar, new ViewStyle { Fills = Solid(s_fill), Lengths = [(LengthProperty.Extent, s_tall), (LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, s_halfRow)] }),
        (StyleRole.Strip, s_floating with { Lengths = [(LengthProperty.Inset, Gap.Row)] }),
        (StyleRole.Actions, ViewStyle.Unpainted with { Opacity = Fraction.MinValue, States = [(StyleState.Chosen, s_visible)] }),
        (StyleRole.Header, new ViewStyle { Fills = Solid(s_fill), Type = TypeRole.Title, Lengths = s_sectionLengths.Add(LengthProperty.Extent, s_tall) }),
        (StyleRole.Section, new ViewStyle { Fills = Solid(s_fill), Lengths = s_sectionLengths }),
        (StyleRole.TabList, new ViewStyle { Fills = Solid(s_fill), Lengths = [(LengthProperty.Inset, s_halfRow), (LengthProperty.Gap, s_halfRow)] }),
        (StyleRole.Switcher, ViewStyle.Unpainted),
        (StyleRole.Tab, new ViewStyle { Fills = Seq<Paint>(), Text = s_soft, Lengths = s_sectionLengths.Add(LengthProperty.Extent, s_tall), States = s_tones + s_picked }),
        (StyleRole.Card, s_floating with { Clips = true, States = (s_floating.States + Emphasized(s_ringed) + s_reached).AddOrUpdate(StyleState.Refused, s_refused),
            Lengths = [(LengthProperty.Inset, Gap.Inset)], Within = [(StyleRole.Card, s_nested)] }),
        (StyleRole.Body, new ViewStyle { Lengths = [(LengthProperty.Inset, Gap.Cell)], States = s_unbounded }),
        (StyleRole.Dialog, s_floating with { Fills = Solid(s_ground),
            Lengths = [(LengthProperty.Measure, new StyleLength { Controls = 18f }), (LengthProperty.Inset, Gap.Inset), (LengthProperty.Gap, Gap.Cell)] }),
        (StyleRole.Sheets, ViewStyle.Unpainted with { StacksReversed = true }),
        (StyleRole.Sheet, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Inset, new StyleLength { Gaps = [(Gap.Cell, 2f)] }), (LengthProperty.Gap, new StyleLength { Gaps = [(Gap.Row, 2f)] }),
            (LengthProperty.Measure, new StyleLength { Controls = 14f })] }),
        (StyleRole.Hud, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, s_halfRow)],
            Within = [(StyleRole.Well, new ViewStyle { Lengths = [(LengthProperty.Extent, new StyleLength { Controls = 4f })] })] }),
        (StyleRole.Popover, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Inset, Gap.Inner), (LengthProperty.Gap, Gap.Row), (LengthProperty.Measure, new StyleLength { Controls = 24f })] }),
        (StyleRole.Tooltip, ViewStyle.Unpainted with { Type = TypeRole.Note, Lengths = [(LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, s_halfRow),
            (LengthProperty.Measure, new StyleLength { Controls = 12f })] }),
        (StyleRole.Tag, s_floating with { Lengths = [(LengthProperty.Inset, Gap.Inner)], States = s_floating.States.AddOrUpdate(StyleState.Refused, s_refused) }),
        (StyleRole.Menu, s_floating with { Lengths = [(LengthProperty.Inset, Gap.Row)] }),
        (StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength { Gaps = [(Gap.Cell, 2f)] })] }),
        (StyleRole.Scrim, ViewStyle.Unpainted with { Fills = Solid(s_dark with { Alpha = Fraction.Create(0.32f) }) }),
        (StyleRole.Button, new ViewStyle {
            Fills = Solid(s_fill), Text = s_strong, Lengths = s_controlLengths,
            States = s_picked + s_edits + s_bounded + HashMap((StyleState.Primary, s_chosen), (StyleState.Borderless, s_borderless),
                (StyleState.Destructive, Texted(s_failed)), (StyleState.Busy, s_busy)),
        }),
        (StyleRole.Field, new ViewStyle {
            Clips = true, Fills = Solid(s_fill), Text = s_strong, Lengths = s_controlLengths.Add(LengthProperty.Slop, s_none),
            States = s_edits + s_signaled + s_bounded + HashMap((StyleState.Borderless, s_borderless), (StyleState.Busy, s_busy)),
            Within = [(StyleRole.Handle, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, s_none)] }), (StyleRole.Span, ViewStyle.Unpainted with { Fills = Solid(s_accent) })],
        }),
        (StyleRole.Toggle, new ViewStyle { Fills = Solid(s_fill), Strokes = Seq(new Stroke(s_mark)), Text = s_strong, Lengths = [(LengthProperty.Extent, new StyleLength { Icons = 1f })],
            States = Checked(s_chosen) }),
        (StyleRole.Switch, new ViewStyle {
            Fills = Solid(s_mark), Shape = s_pill, Lengths = [(LengthProperty.Extent, new StyleLength { Controls = 3f / 4f }), (LengthProperty.Inset, s_halfRow)],
            States = [(StyleState.Chosen, Filled(s_accent))],
            Within = [(StyleRole.Handle, ViewStyle.Unpainted with { Fills = Solid(s_ground), Shape = s_pill, Lengths = [(LengthProperty.Extent, Gap.Float)] })],
        }),
        (StyleRole.Segment, new ViewStyle {
            Fills = Solid(s_fill), Lengths = [(LengthProperty.Inset, s_halfRow), (LengthProperty.Gap, s_halfRow)], States = s_bounded,
            Within = [(StyleRole.Button, new ViewStyle { Fills = Seq<Paint>(),
                States = s_tones + s_edits + s_unbounded + HashMap((StyleState.Chosen, s_chosen with { Fills = Seq<Paint>() })) })],
        }),
        (StyleRole.ChosenFill, ViewStyle.Unpainted with { Fills = Solid(s_accent), States = [(StyleState.Inactive, Filled(s_pressed))] }),
        (StyleRole.Chip, new ViewStyle {
            Fills = Solid(s_fill), Shape = s_pill, Lengths = [(LengthProperty.Extent, new StyleLength { Controls = 11f / 12f }), (LengthProperty.Inset, Gap.Inner), (LengthProperty.Gap, Gap.Row)],
            States = s_picked + s_bounded, Within = [(StyleRole.Dismiss, new ViewStyle { Lengths = [(LengthProperty.Icon, new StyleLength { Gaps = [(Gap.Cell, 2f)] })] })],
        }),
        (StyleRole.Indicator, new ViewStyle { Fills = Solid(s_accent), Shape = s_pill, Lengths = [(LengthProperty.Extent, Gap.Cell)], States = Signals(Filled) }),
        (StyleRole.Divider, new ViewStyle { Fills = Solid(s_mark), Lengths = [(LengthProperty.Extent, new StyleLength { Stems = 1f })] }),
        (StyleRole.Scrollbar, new ViewStyle { Fills = Solid(s_mark), Shape = s_pill, Lengths = [(LengthProperty.Extent, Gap.Row)], States = [(StyleState.Hovered, Filled(s_soft))] }),
        (StyleRole.Track, new ViewStyle { Strokes = Seq(new Stroke(s_mark)), Text = s_strong, Shape = s_pill, Lengths = [(LengthProperty.Extent, Gap.Row)],
            States = [(StyleState.Busy, s_busy with { Fills = Seq(s_shimmer) })] }),
        (StyleRole.Span, new ViewStyle { Fills = Solid(s_fill), Text = s_strong, Lengths = [(LengthProperty.Reach, Gap.Row), (LengthProperty.Radius, new StyleLength { Controls = 1f / 12f })] }),
        (StyleRole.Ring, s_outlined with { Lengths = [(LengthProperty.Extent, new StyleLength { Gaps = [(Gap.Cell, 2f)] }), (LengthProperty.Reach, Gap.Cell)] }),
        (StyleRole.Needle, s_outlined with { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f }), (LengthProperty.Reach, Gap.Cell)] }),
        (StyleRole.Stop, s_outlined with { Fills = Solid(s_ground), Lengths = [(LengthProperty.Extent, Gap.Inner), (LengthProperty.Reach, Gap.Cell)],
            States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_strong), Text = s_ground })] }),
        (StyleRole.Handle, s_outlined with { Fills = Solid(s_ground), Lengths = [(LengthProperty.Extent, new StyleLength { Gaps = [(Gap.Row, 2f)] }), (LengthProperty.Reach, Gap.Cell)],
            States = Between(s_ground, s_strong) + HashMap((StyleState.Changed, Filled(s_changed))) }),
        (StyleRole.EdgeHandle, s_quiet with {
            Lengths = [(LengthProperty.Extent, s_control), (LengthProperty.Inset, Gap.Cell)],
            Within = [(StyleRole.Chevron, Filled(s_inherited))],
            States = [(StyleState.Hovered, ViewStyle.Unpainted), (StyleState.Focused, ViewStyle.Unpainted), (StyleState.Pressed, ViewStyle.Unpainted)],
        }),
        (StyleRole.Spinner, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_accent)), Shape = s_pill, Lengths = [(LengthProperty.Extent, new StyleLength { Icons = 1f }), (LengthProperty.Stroke, new StyleLength { Stems = 2f })],
            States = [(StyleState.Busy, ViewStyle.Unpainted with {
                Fills = Seq<Paint>(Paint.Effect.Validated(
                    """
                    uniform float2 size;
                    uniform float time;
                    uniform float stem;
                    layout(color) uniform half4 tint;
                    half4 main(float2 p) {
                        float2 c = p - size * 0.5;
                        float r = max(0.0, (min(size.x, size.y) - stem) * 0.5);
                        half ring = stem > 0.0 ? half(1.0 - smoothstep(stem * 0.25, stem * 0.75, abs(length(c) - r))) : half(0);
                        half tail = half(fract(atan(c.y, c.x) / 6.28318530718 - time));
                        half a = tint.a * ring * tail;
                        return half4(tint.rgb * a, a);
                    }
                    """,
                    colors: HashMap(("tint", s_inherited)), lengths: HashMap(("stem", LengthProperty.Stroke))).ThrowIfFail()),
                States = [(StyleState.LessMotion, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_accent)) })],
            })],
        }),
        (StyleRole.Selection, Filled(s_accent with { Alpha = Fraction.Create(0.3f) })),
        (StyleRole.FocusRing, Ringed(s_accent) with { Fills = Seq<Paint>(), Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f })],
            States = [(StyleState.Inactive, s_unstroked)] }),
        (StyleRole.Label, new ViewStyle { Type = TypeRole.Label, Lengths = [(LengthProperty.Gap, Gap.Row)], States = s_edits + s_signaled }),
        (StyleRole.Title, ViewStyle.Unpainted with { Type = TypeRole.Title }),
        (StyleRole.Headline, ViewStyle.Unpainted with { Type = TypeRole.Heading }),
        (StyleRole.Caption, s_quiet with { Type = TypeRole.Note, States = s_signaled }),
        (StyleRole.Placeholder, s_quiet),
        (StyleRole.Quiet, s_quiet),
        (StyleRole.Code, ViewStyle.Unpainted with { Type = TypeRole.Code }),
        (StyleRole.OverlayCaption, ViewStyle.Unpainted with { Text = s_strong, TextPaint = new TextPaint { Background = s_ground with { Alpha = Fraction.Create(0.6f) } } }),
        (StyleRole.Keycap, s_quiet with { Fills = Solid(s_fill), Type = TypeRole.Value }),
        (StyleRole.Badge, s_chosen with { Strokes = Seq<Stroke>(), TextStyle = s_semiBold, Type = TypeRole.Note, Shape = s_pill,
            Lengths = [(LengthProperty.Extent, new StyleLength { Gaps = [(Gap.Row, 2f)] }), (LengthProperty.Inset, Gap.Row)] }),
        (StyleRole.Mark, ViewStyle.Unpainted with { TextPaint = Marked(s_warning), States = Signals(static signal => new ViewStyle { TextPaint = Marked(signal) }) }),
        (StyleRole.Emphasis, ViewStyle.Unpainted with { TextStyle = s_italic }),
        (StyleRole.Strong, ViewStyle.Unpainted with { TextStyle = s_semiBold }),
        (StyleRole.Link, ViewStyle.Unpainted with { Text = s_accent, TextStyle = new TextStyle { Underline = UnderlineStyle.SkipInk } }),
        (StyleRole.Stat, ViewStyle.Unpainted with { Type = TypeRole.Figure, States = s_signaled }),
        (StyleRole.ListRow, new ViewStyle { Fills = Seq<Paint>(), Lengths = [(LengthProperty.Extent, s_control), (LengthProperty.Inset, Gap.Cell), (LengthProperty.Gap, Gap.Cell)],
            States = (s_tones + s_picked + s_edits + s_signaled + s_reached).AddOrUpdate(StyleState.Refused, s_refused) }),
        (StyleRole.FieldRow, ViewStyle.Unpainted with {
            Within = [(StyleRole.Chevron, new ViewStyle { Opacity = Fraction.MinValue, States = [(StyleState.Changed, s_visible)] })],
            States = s_reached.Add(StyleState.Changed, new ViewStyle { Within = [(StyleRole.Chevron, s_visible)] }),
        }),
        (StyleRole.Sentence, ViewStyle.Unpainted with {
            Type = TypeRole.Prose,
            Within = toHashMap(Seq(StyleRole.Field, StyleRole.Button).Map(static role => (role, ViewStyle.Unpainted with {
                Type = TypeRole.Prose, TextStyle = new TextStyle { Underline = UnderlineStyle.SkipInk },
                Lengths = [(LengthProperty.Inset, s_none), (LengthProperty.Extent, s_none)],
                States = s_unbounded.Add(StyleState.Disabled, new ViewStyle { TextStyle = new TextStyle { Underline = UnderlineStyle.None } }),
            }))),
        }),
        (StyleRole.Cell, new ViewStyle { Fills = Seq<Paint>(), Type = TypeRole.Value, Lengths = s_controlLengths, States = s_tones + s_picked + s_edits + s_signaled }),
        (StyleRole.Gutter, new ViewStyle { Fills = Solid(s_fill), Text = s_soft, Type = TypeRole.Note, Lengths = [(LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, Gap.Row)],
            States = [(StyleState.Chosen, Texted(s_strong))] }),
        (StyleRole.Line, new ViewStyle { Type = TypeRole.Value, Lengths = [(LengthProperty.Extent, Gap.Inset), (LengthProperty.Inset, Gap.Row)],
            States = Signals(static signal => Filled(signal with { Alpha = Fraction.Create(0.16f) })) + HashMap((StyleState.Chosen, s_nested)) }),
        (StyleRole.Lane, new ViewStyle {
            Lengths = [(LengthProperty.Extent, s_tall), (LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, Gap.Row)],
            States = s_tones + HashMap((StyleState.Chosen, Filled(new ColorValue.Fill(StyleState.Hovered)))),
            Within = [(StyleRole.Card, s_nested with { Lengths = [(LengthProperty.Inset, Gap.Row), (LengthProperty.Gap, Gap.Row)] })],
        }),
        (StyleRole.Port, ViewStyle.Unpainted with { Fills = Solid(s_data), Strokes = Seq(new Stroke(s_ground)), Shape = s_pill,
            Lengths = [(LengthProperty.Extent, Gap.Inner), (LengthProperty.Reach, Gap.Row), (LengthProperty.Stroke, new StyleLength { Stems = 1.5f })], States = Emphasized(s_ringed) }),
        (StyleRole.Wire, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_data)), Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f }), (LengthProperty.Reach, Gap.Row)],
            States = Emphasized(s_ringed with { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2.5f })] }) }),
        (StyleRole.Group, new ViewStyle { Fills = Solid(s_fill), Lengths = [(LengthProperty.Inset, Gap.Inner), (LengthProperty.Gap, Gap.Cell)], States = [(StyleState.Chosen, s_ringed)] }),
        (StyleRole.Grid, ViewStyle.Unpainted with { Strokes = Butt(s_mark) }),
        (StyleRole.GridFine, ViewStyle.Unpainted with { Strokes = Butt(s_fill) }),
        (StyleRole.Trace, new ViewStyle { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1.5f })] }),
        (StyleRole.Series, new ViewStyle {
            Fills = Solid(s_data),
            Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1.5f })],
            States = [
                (StyleState.Highlighted, s_ringed with { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f })] }),
                (StyleState.WithoutColor, new ViewStyle {
                    Strokes = Seq(new Stroke(s_data) {
                        Patterns = [[PathEffect.Dash.Validated([4f, 2f, 1f, 2f]).ThrowIfFail()], [],
                            [PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail()], [PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail()]],
                    }),
                }),
            ],
        }),
        (StyleRole.Contour, new ViewStyle { Fills = Seq<Paint>(), Strokes = Seq(new Stroke(s_data)), Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })] }),
        (StyleRole.IndexContour, new ViewStyle { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 5f / 3f })] }),
        (StyleRole.Tick, s_quiet with { Type = TypeRole.Note, Lengths = [(LengthProperty.Gap, Gap.Row)], States = [(StyleState.Chosen, Texted(s_strong))] }),
        (StyleRole.Legend, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, Gap.Inner)] }),
        (StyleRole.Crosshair, ViewStyle.Unpainted with { Strokes = Butt(s_strong with { Alpha = Fraction.Half }) }),
        (StyleRole.Readout, ViewStyle.Unpainted with { Fills = Solid(s_ground with { Alpha = Fraction.Create(0.85f) }), Text = s_strong, Type = TypeRole.Value,
            Lengths = [(LengthProperty.Inset, Gap.Row), (LengthProperty.Radius, new StyleLength { Controls = 1f / 6f })], States = s_signaled }),
        (StyleRole.Icon, ViewStyle.Unpainted with { Fills = Solid(s_inherited) }),
        (StyleRole.Chevron, Glyph(Regular.ChevronRight, s_soft, mirrors: true) with { States = [(StyleState.Chosen, new ViewStyle { Turn = 90f })] }),
        (StyleRole.Checkmark, Glyph(Regular.Check, s_inherited) with { Fills = Seq<Paint>(),
            States = [(StyleState.Chosen, Filled(s_inherited)), (StyleState.Mixed, Glyph(Regular.Minus, s_inherited))] }),
        (StyleRole.Dismiss, Glyph(Regular.X, s_soft)),
        (StyleRole.Magnifier, Glyph(Regular.Search, s_soft)),
        (StyleRole.Add, Glyph(Regular.Plus, s_inherited)),
        (StyleRole.Subtract, Glyph(Regular.Minus, s_inherited)),
        (StyleRole.Overflow, Glyph(Regular.Ellipsis, s_soft)),
        (StyleRole.Revert, Glyph(Regular.Undo2, s_inherited)),
        (StyleRole.Pin, Glyph(Regular.Pin, s_soft) with { States = [(StyleState.Chosen, Filled(s_accent))] }),
        (StyleRole.Visibility, Glyph(Regular.Eye, s_inherited) with { States = [(StyleState.Disabled, Glyph(Regular.EyeOff, s_soft))] }),
        (StyleRole.Lock, Glyph(Regular.Lock, s_inherited) with { States = [(StyleState.Disabled, Glyph(Regular.LockOpen, s_soft))] }),
        (StyleRole.Status, Glyph(Regular.Info, s_accent) with { States = [(StyleState.Good, Glyph(Regular.CircleCheck, new ColorValue.Hue(HueRole.Good))),
            (StyleState.Warning, Glyph(Regular.TriangleAlert, s_warning)), (StyleState.Refused, Glyph(Regular.CircleX, s_failed))] }),
        (StyleRole.Sorter, Glyph(Regular.ArrowUpDown, s_soft) with { States = [(StyleState.Chosen, Glyph(Regular.ArrowUp, s_inherited)),
            (StyleState.Descending, Glyph(Regular.ArrowUp, s_inherited) with { Turn = 180f })] }),
        (StyleRole.Grip, Glyph(Regular.GripVertical, s_soft)),
        (StyleRole.Well, new ViewStyle {
            Clips = true, Fills = Solid(s_dark), Strokes = Seq(new Stroke(s_dark with { Alpha = Fraction.Half })), Text = s_wellText,
            Lengths = [(LengthProperty.Extent, new StyleLength { Controls = 3f / 4f }), (LengthProperty.Reach, Gap.Cell), (LengthProperty.Inset, new StyleLength { Controls = 0.3f }), (LengthProperty.Gap, Gap.Row),
                (LengthProperty.Radius, new StyleLength { Controls = 1f / 8f })],
            Within = [
                (StyleRole.Field, new ViewStyle { Fills = Solid(s_light with { Alpha = Fraction.Create(0.16f) }), Strokes = Seq(new Stroke(s_light with { Alpha = Fraction.Create(0.2f) })),
                    Text = s_wellText }),
                (StyleRole.Handle, new ViewStyle { Fills = Solid(s_dark), Strokes = Seq(new Stroke(s_light with { Alpha = Fraction.Create(0.75f) })), Text = s_wellText,
                    States = Between(s_dark, s_light) }),
                (StyleRole.Grid, Ruled(Fraction.Create(0.2f), Fraction.Create(0.4f))),
                (StyleRole.GridFine, Ruled(Fraction.Create(0.08f), Fraction.Create(0.2f))),
                (StyleRole.Trace, new ViewStyle { Fills = Solid(s_light with { Alpha = Fraction.Create(0.25f) }), Strokes = Seq(new Stroke(s_light with { Alpha = Fraction.Create(0.75f) })),
                    Blend = Blenders.Plus }),
                (StyleRole.Series, new ViewStyle {
                    Fills = Solid(s_data with { Alpha = Fraction.Create(0.75f) }), Strokes = Seq(new Stroke(s_data)), Blend = Blenders.Plus,
                }),
                (StyleRole.Selection, Filled(s_light with { Alpha = Fraction.Create(0.39f) })),
                (StyleRole.Card, new ViewStyle { Text = s_strong, Lengths = [(LengthProperty.Inset, s_none), (LengthProperty.Extent, s_control)] }),
                (StyleRole.Label, ViewStyle.Unpainted with { Text = s_wellText, Type = TypeRole.Value }),
            ],
        }),
    ]);

    public static StyleSheet Hueless { get; } = new([
        (StyleRole.Accent, s_inked),
        (StyleRole.Button, new ViewStyle { States = [(StyleState.Chosen, s_inked), (StyleState.Primary, s_inked)] }),
        (StyleRole.Tab, s_chosenInked),
        (StyleRole.Toggle, new ViewStyle { States = Checked(s_inked) }),
        (StyleRole.Switch, new ViewStyle { States = [(StyleState.Chosen, Filled(s_strong))] }),
        (StyleRole.Segment, new ViewStyle { Within = [(StyleRole.Button, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Text = s_inked.Text })] })] }),
        (StyleRole.ChosenFill, Filled(s_strong)),
        (StyleRole.Chip, s_chosenInked),
        (StyleRole.ListRow, s_chosenInked),
        (StyleRole.Cell, s_chosenInked),
        (StyleRole.Indicator, Filled(s_strong)),
        (StyleRole.Badge, s_inked),
        (StyleRole.Field, new ViewStyle { Within = [(StyleRole.Span, Filled(s_pressed))] }),
        (StyleRole.Selection, Filled(s_pressed)),
        (StyleRole.Divider, new ViewStyle { Fills = Seq<Paint>() }),
        (StyleRole.FocusRing, Ringed(s_strong)),
        (StyleRole.Spinner, Stroked(s_strong)),
        (StyleRole.Link, Texted(s_strong)),
        (StyleRole.Pin, new ViewStyle { States = [(StyleState.Chosen, Filled(s_strong))] }),
    ]);

    [Description("Lines of a dense panel in three ranks, wider as they grow brighter, with full strength left to letters and data")]
    public static StyleSheet Instrument { get; } = new([
        (StyleRole.GridFine, Ranked(0.5f, Fraction.Create(0.34f))),
        (StyleRole.Grid, Ranked(1f, Fraction.Create(0.44f))),
        (StyleRole.Card, Ranked(1f, Fraction.Create(0.44f))),
        (StyleRole.Well, Ranked(1f, Fraction.Create(0.44f)) with { Within = [(StyleRole.GridFine, Ranked(0.5f, Fraction.Create(0.34f))), (StyleRole.Grid, Ranked(1f, Fraction.Create(0.44f))), (StyleRole.Trace, Ranked(1.5f, Fraction.Create(0.61f)))] }),
        (StyleRole.Divider, Filled(s_strong with { Alpha = Fraction.Create(0.44f) })),
        (StyleRole.Trace, Ranked(1.5f, Fraction.Create(0.61f))),
        (StyleRole.Ring, Ranked(1.5f, Fraction.Create(0.61f))),
        (StyleRole.Needle, Ranked(1.5f, Fraction.Create(0.61f))),
        (StyleRole.Crosshair, Ranked(1.5f, Fraction.Create(0.61f))),
        (StyleRole.Contour, new ViewStyle { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 0.5f })] }),
        (StyleRole.IndexContour, new ViewStyle { Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })] }),
        (StyleRole.Label, Texted(s_strong)),
        (StyleRole.Caption, Texted(s_strong)),
        (StyleRole.Tick, Texted(s_strong)),
    ]);

    public Seq<StyleRole> Roles => toSeq(Styles.Keys).Strict();
    private HashMap<Type, ControlStyle> Controls { get; init; }
    private bool IsEmpty => Styles.IsEmpty && Controls.IsEmpty;

    public ViewStyle Resolve(StyleRole role) => s_prepared.GetOrCreateValue(this).GetValue(role, key => Monoid.combine(key.Lineage.Rev().Choose(Styles.Find)));

    public StyleSheet With(StyleRole role, ViewStyle style)
        => ReferenceEquals(style, ViewStyle.Empty) ? this : this with { Styles = Styles.AddOrUpdate(role, under => under.Combine(style), () => style) };

    public StyleSheet With<T>(T style) where T : Monoid<T>
        => this with { Controls = Controls.AddOrUpdate(typeof(T), new ControlStyle<T>(Of<T>().Combine(style))) };

    public T Of<T>() where T : Monoid<T>
        => Controls.Find(typeof(T)).Bind(static held => held is ControlStyle<T> { Value: var style } ? Some(style) : None).IfNone(static () => T.Empty);

    public StyleSheet Combine(StyleSheet rhs)
        => rhs.IsEmpty ? this
            : IsEmpty ? rhs
            : s_combined.GetOrCreateValue(this).GetOrAdd(rhs,
                over => new(Styles.Union(over.Styles, Merge: static (_, under, next) => under.Combine(next))) {
                    Controls = Controls.Union(over.Controls, Merge: static (_, under, next) => under.Combine(next)),
                });

    // --- [ROWS]

    private static Seq<Paint> Solid(ColorValue color) => [color];

    private static ViewStyle Filled(ColorValue color) => new() { Fills = Solid(color) };

    private static ViewStyle Stroked(ColorValue color) => new() { Strokes = Seq(new Stroke(color)) };

    private static ViewStyle Ringed(ColorValue color) => new() { Strokes = Seq(new Stroke(color) { Alignment = StrokeAlignment.Outside }) };

    private static ViewStyle Texted(ColorValue color) => new() { Text = color };

    private static ViewStyle Glyph(string outline, ColorValue color, bool mirrors = false)
        => Filled(color) with { Shape = new Shape.Icon(IconGrid.Lucide, Shape.Outlined.Validated(outline).ThrowIfFail()) { Mirrors = mirrors } };

    private static TextPaint Marked(ColorValue signal) => new() { Background = signal with { Alpha = Fraction.Create(0.4f) } };

    private static Seq<Stroke> Butt(ColorValue color) => [new Stroke(color) { Cap = SKStrokeCap.Butt }];

    private static ViewStyle Ranked(float stems, Fraction tone)
        => new() { Strokes = Butt(s_strong with { Alpha = tone }), Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = stems })] };

    private static ViewStyle Ruled(Fraction resting, Fraction enhanced)
        => ViewStyle.Unpainted with { Strokes = Butt(s_light with { Alpha = resting }), States = [(StyleState.MoreContrast, new ViewStyle { Strokes = Butt(s_light with { Alpha = enhanced }) })] };

    private static HashMap<StyleState, ViewStyle> Between(ColorValue start, ColorValue end)
        => toHashMap(Seq((Tone: StyleState.Hovered, Amount: Fraction.Create(0.16f)), (Tone: StyleState.Pressed, Amount: Fraction.Create(0.24f)),
            (Tone: StyleState.Dragged, Amount: Fraction.Create(0.24f))).Map(step => (step.Tone, Filled(new ColorValue.Mixed(start, end, step.Amount)))));

    private static HashMap<StyleState, ViewStyle> Checked(ViewStyle style) => toHashMap(Seq(StyleState.Chosen, StyleState.Mixed).Map(state => (state, style with { Strokes = Seq<Stroke>() })));

    private static HashMap<StyleState, ViewStyle> Emphasized(ViewStyle style) => [(StyleState.Chosen, style), (StyleState.Highlighted, style)];

    private static HashMap<StyleState, ViewStyle> Signals(Func<ColorValue, ViewStyle> style)
        => toHashMap(Seq((State: StyleState.Good, Hue: HueRole.Good), (State: StyleState.Warning, Hue: HueRole.Warning), (State: StyleState.Refused, Hue: HueRole.Failed))
            .Map(signal => (signal.State, style(new ColorValue.Hue(signal.Hue)))));
}

internal abstract record ControlStyle {
    internal abstract ControlStyle Combine(ControlStyle rhs);
}

internal sealed record ControlStyle<T>(T Value) : ControlStyle where T : Monoid<T> {
    internal override ControlStyle Combine(ControlStyle rhs) => rhs is ControlStyle<T> { Value: var over } ? new ControlStyle<T>(Value.Combine(over)) : this;
}
