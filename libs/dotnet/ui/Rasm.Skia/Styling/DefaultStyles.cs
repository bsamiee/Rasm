using System.Runtime.Intrinsics;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.Skia.Styling;

internal static class DefaultStyles {
    // --- [TOKENS]

    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_strong = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_soft = new ColorValue.Ink(Ink.Soft);
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);
    private static readonly ColorValue s_fill = new ColorValue.Fill();
    private static readonly ColorValue s_pressed = new ColorValue.Fill(StyleState.Pressed);
    private static readonly ColorValue s_accent = new ColorValue.Hue(PaletteHue.Accent);
    private static readonly ColorValue s_changed = new ColorValue.Hue(PaletteHue.Changed);
    private static readonly ColorValue s_failed = new ColorValue.Hue(PaletteHue.Failed);
    private static readonly ColorValue s_onAccent = new ColorValue.Contrasting(s_accent, [s_ground, s_strong]);
    private static readonly ColorValue s_onInk = new ColorValue.Contrasting(s_strong, [s_ground, s_strong]);
    private static readonly ColorValue s_inherited = new ColorValue.Current(Channel.Text);
    private static readonly ColorValue s_data = new ColorValue.Data();
    private static readonly ColorValue.Relative s_dark = new(s_ground, ColourSpace.Oklch) { Scale = Vector256.Create(0d, 1d, 1d, 0d), Offset = Vector256.Create(0d, 0d, 0d, 1d) };
    private static readonly ColorValue.Relative s_light = s_dark with { Offset = Vector256.Create(1d, 0d, 0d, 1d) };
    private static readonly ColorValue s_wellText = s_light with { Alpha = new Fraction(0.7f) };

    // --- [LENGTHS]

    private static readonly Metric s_none = new Metric.Controls(0f);
    private static readonly Metric s_control = new Metric.Controls(1f);
    private static readonly Metric s_tall = new Metric.Controls(7f / 6f);
    private static readonly Metric s_halfRow = new Metric.Gaps(Gap.Row, 0.5f);
    private static readonly HashMap<StyleLength, Metric> s_controlLengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell), (StyleLength.Gap, Gap.Row)];
    private static readonly HashMap<StyleLength, Metric> s_sectionLengths = [(StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Cell)];

    // --- [FACES]

    private static readonly TextFace s_semiBold = new() { Weight = SKFontStyleWeight.SemiBold };
    private static readonly TextFace s_italic = new() { Italic = true };

    // --- [MATERIALS]

    private static readonly Material s_shimmer = Material.Drawn.Validated(
        """
        uniform float2 size;
        uniform float time;
        layout(color) uniform half4 base;
        layout(color) uniform half4 sweep;
        half4 main(float2 p) {
            float head = fract(time * 0.8) * 1.6 - 0.3;
            half a = half(1.0 - smoothstep(0.0, 0.15, abs(p.x / max(size.x, 1.0) - head)));
            half4 c = mix(base, sweep, a);
            return half4(c.rgb * c.a, c.a);
        }
        """,
        colors: HashMap(("base", s_strong with { Alpha = new Fraction(0.12f) }), ("sweep", s_accent))).ThrowIfFail();

    // --- [STYLES]

    private static readonly Shape s_pill = new Shape.Capsule();
    private static readonly ViewStyle s_ringed = new() { Strokes = Seq(new Stroke(s_accent)) };
    private static readonly ViewStyle s_chosen = new() { Fills = Solid(s_accent), Text = s_onAccent };
    private static readonly ViewStyle s_inked = new() { Fills = Solid(s_strong), Text = s_onInk };
    private static readonly ViewStyle s_outlined = ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_strong)), Text = s_strong };
    private static readonly ViewStyle s_floating = ViewStyle.Unpainted with { States = [(StyleState.MoreContrast, new ViewStyle { Strokes = Seq(new Stroke(s_mark)) })] };
    private static readonly ViewStyle s_nested = new() { Fills = Solid(s_fill) };
    private static readonly ViewStyle s_quiet = ViewStyle.Unpainted with { Text = s_soft };
    private static readonly HashMap<StyleState, ViewStyle> s_tones = [(StyleState.Hovered, s_nested), (StyleState.Pressed, s_nested), (StyleState.Dragged, s_nested)];
    private static readonly ViewStyle s_borderless = new() { Fills = Seq<Material>(), States = s_tones };
    private static readonly ViewStyle s_busy = new() {
        Fills = Seq(new Material.Solid(s_fill), s_shimmer),
        States = [(StyleState.LessMotion, new ViewStyle { Fills = Solid(s_pressed) })],
    };
    private static readonly HashMap<StyleState, ViewStyle> s_edits = [(StyleState.Changed, new ViewStyle { Text = s_changed }),
        (StyleState.Pending, new ViewStyle { Face = s_italic })];
    private static readonly HashMap<StyleState, ViewStyle> s_signaled = Signals(static signal => new ViewStyle { Text = signal });
    private static readonly HashMap<StyleState, ViewStyle> s_picked = [(StyleState.Chosen, s_chosen),
        (StyleState.Inactive, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_pressed), Text = s_strong })] })];
    private static readonly ViewStyle s_chosenInked = new() { States = [(StyleState.Chosen, s_inked)] };
    private static readonly ViewStyle s_refused = new() { Text = s_failed, Strokes = Seq(new Stroke(s_failed)) };
    private static readonly ViewStyle s_visible = new() { Opacity = Fraction.MaxValue };
    private static readonly ViewStyle s_acting = new() { Within = [(StyleRole.Actions, s_visible), (StyleRole.Chevron, s_visible)] };
    private static readonly HashMap<StyleState, ViewStyle> s_reached = [(StyleState.HoverWithin, s_acting), (StyleState.FocusWithin, s_acting)];

    private static readonly StyleSheet s_structural = new([
        (StyleRole.Window, new ViewStyle { Fills = Solid(s_ground) }),
        (StyleRole.Accent, new ViewStyle { Fills = Solid(s_accent), Text = s_onAccent }),
        (StyleRole.Panel, new ViewStyle { Within = [(StyleRole.Card, s_nested)] }),
        (StyleRole.Toolbar, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Extent, s_tall), (StyleLength.Inset, Gap.Row), (StyleLength.Gap, s_halfRow)] }),
        (StyleRole.Strip, s_floating),
        (StyleRole.Actions, ViewStyle.Unpainted with { Opacity = Fraction.MinValue, States = [(StyleState.Chosen, s_visible)] }),
        (StyleRole.Header, new ViewStyle { Fills = Solid(s_fill), Type = TypeRole.Title, Lengths = s_sectionLengths.Add(StyleLength.Extent, s_tall) }),
        (StyleRole.Section, new ViewStyle { Fills = Solid(s_fill), Lengths = s_sectionLengths }),
        (StyleRole.TabList, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Inset, s_halfRow), (StyleLength.Gap, s_halfRow)] }),
        (StyleRole.Switcher, ViewStyle.Unpainted),
        (StyleRole.Tab, new ViewStyle { Fills = Seq<Material>(), Text = s_soft, Lengths = s_sectionLengths.Add(StyleLength.Extent, s_tall), States = s_tones + s_picked }),
        (StyleRole.Card, s_floating with { Clip = Clipping.Content, States = (s_floating.States + Emphasized(s_ringed)
            + s_reached).AddOrUpdate(StyleState.Refused, s_refused), Within = [(StyleRole.Card, s_nested)] }),
        (StyleRole.Body, new ViewStyle { States = [(StyleState.MoreContrast, new ViewStyle { Strokes = Seq<Stroke>() })] }),
        (StyleRole.Dialog, s_floating with {
            Fills = Solid(s_ground),
            Lengths = [(StyleLength.Measure, new Metric.Controls(18f)), (StyleLength.Gap, Gap.Cell)],
        }),
        (StyleRole.Sheets, ViewStyle.Unpainted with { Order = StackingOrder.Reverse }),
        (StyleRole.Sheet, ViewStyle.Unpainted with { Lengths = [(StyleLength.Inset, new Metric.Gaps(Gap.Cell, 2f)),
            (StyleLength.Gap, new Metric.Gaps(Gap.Row, 2f)), (StyleLength.Measure, new Metric.Controls(14f))] }),
        (StyleRole.Hud, ViewStyle.Unpainted with {
            Lengths = [(StyleLength.Inset, Gap.Row), (StyleLength.Gap, s_halfRow)],
            Within = [(StyleRole.Well, new ViewStyle { Lengths = [(StyleLength.Extent, new Metric.Controls(4f))] })],
        }),
        (StyleRole.Popover, ViewStyle.Unpainted with { Lengths = [(StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Row), (StyleLength.Measure, new Metric.Controls(24f))] }),
        (StyleRole.Tooltip, ViewStyle.Unpainted with { Type = TypeRole.Note, Lengths = [(StyleLength.Inset, Gap.Row),
            (StyleLength.Gap, s_halfRow), (StyleLength.Measure, new Metric.Controls(12f))] }),
        (StyleRole.Tag, s_floating with { States = s_floating.States.AddOrUpdate(StyleState.Refused, s_refused) }),
        (StyleRole.Menu, s_floating),
        (StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Gaps(Gap.Cell, 2f))] }),
        (StyleRole.Scrim, ViewStyle.Unpainted with { Fills = Solid(s_dark with { Alpha = new Fraction(0.32f) }) }),
        (StyleRole.Button, new ViewStyle {
            Fills = Solid(s_fill),
            Text = s_strong,
            Lengths = s_controlLengths,
            States = s_picked + s_edits + HashMap(
                (StyleState.Primary, s_chosen),
                (StyleState.Borderless, s_borderless),
                (StyleState.Destructive, new ViewStyle { Text = s_failed }),
                (StyleState.Busy, s_busy)),
        }),
        (StyleRole.Field, new ViewStyle {
            Clip = Clipping.Content,
            Fills = Solid(s_fill),
            Text = s_strong,
            Lengths = s_controlLengths.Add(StyleLength.Slop, s_none),
            States = s_edits + s_signaled + HashMap((StyleState.Borderless, s_borderless), (StyleState.Busy, s_busy)),
            Within = [
                (StyleRole.Handle, ViewStyle.Unpainted with { Lengths = [(StyleLength.Extent, s_none)] }),
                (StyleRole.Span, ViewStyle.Unpainted with { Fills = Solid(s_accent) }),
            ],
        }),
        (StyleRole.Toggle, new ViewStyle {
            Fills = Solid(s_fill),
            Strokes = Seq(new Stroke(s_mark)),
            Text = s_strong,
            Lengths = [(StyleLength.Extent, new Metric.Icons(1f))],
            States = Checked(s_chosen),
        }),
        (StyleRole.Switch, new ViewStyle {
            Fills = Solid(s_mark),
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, new Metric.Controls(3f / 4f)), (StyleLength.Inset, s_halfRow)],
            States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_accent) })],
            Within = [(StyleRole.Handle, ViewStyle.Unpainted with { Fills = Solid(s_ground), Shape = s_pill, Lengths = [(StyleLength.Extent, Gap.Float)] })],
        }),
        (StyleRole.Segment, new ViewStyle {
            Fills = Solid(s_fill),
            Lengths = [(StyleLength.Inset, s_halfRow), (StyleLength.Gap, s_halfRow)],
            Within = [(StyleRole.Button, new ViewStyle { Fills = Seq<Material>(),
                States = s_tones + s_edits + HashMap((StyleState.Chosen, new ViewStyle { Fills = Seq<Material>(), Text = s_onAccent })) })],
        }),
        (StyleRole.ChosenFill, ViewStyle.Unpainted with { Fills = Solid(s_accent), States = [(StyleState.Inactive, new ViewStyle { Fills = Solid(s_pressed) })] }),
        (StyleRole.Chip, new ViewStyle {
            Fills = Solid(s_fill),
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, new Metric.Controls(11f / 12f)), (StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Row)],
            States = s_picked,
            Within = [(StyleRole.Dismiss, new ViewStyle { Lengths = [(StyleLength.Icon, new Metric.Gaps(Gap.Cell, 2f))] })],
        }),
        (StyleRole.Indicator, new ViewStyle { Fills = Solid(s_accent), Shape = s_pill, Lengths = [(StyleLength.Extent, Gap.Cell)],
            States = Signals(static signal => new ViewStyle { Fills = Solid(signal) }) }),
        (StyleRole.Divider, new ViewStyle { Fills = Solid(s_mark), Lengths = [(StyleLength.Extent, new Metric.Stems(1f))] }),
        (StyleRole.Scrollbar, new ViewStyle { Fills = Solid(s_mark), Shape = s_pill, Lengths = [(StyleLength.Extent, Gap.Row)],
            States = [(StyleState.Hovered, new ViewStyle { Fills = Solid(s_soft) })] }),
        (StyleRole.Track, new ViewStyle {
            Strokes = Seq(new Stroke(s_mark)),
            Text = s_strong,
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, Gap.Row)],
            States = [(StyleState.Busy, s_busy with { Fills = Seq(s_shimmer) })],
        }),
        (StyleRole.Span, new ViewStyle { Fills = Solid(s_fill), Text = s_strong, Lengths = [(StyleLength.Reach, Gap.Row), (StyleLength.Radius, new Metric.Controls(1f / 12f))] }),
        (StyleRole.Ring, s_outlined with { Lengths = [(StyleLength.Extent, new Metric.Gaps(Gap.Cell, 2f)), (StyleLength.Reach, Gap.Cell)] }),
        (StyleRole.Needle, s_outlined with { Lengths = [(StyleLength.Stroke, new Metric.Stems(2f)), (StyleLength.Reach, Gap.Cell)] }),
        (StyleRole.Stop, s_outlined with {
            Fills = Solid(s_ground),
            Lengths = [(StyleLength.Extent, Gap.Inner), (StyleLength.Reach, Gap.Cell)],
            States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_strong), Text = s_ground })],
        }),
        (StyleRole.Handle, s_outlined with {
            Fills = Solid(s_ground),
            Lengths = [(StyleLength.Extent, new Metric.Gaps(Gap.Row, 2f)), (StyleLength.Reach, Gap.Cell)],
            States = Between(s_ground, s_strong) + HashMap((StyleState.Changed, new ViewStyle { Fills = Solid(s_changed) })),
        }),
        (StyleRole.EdgeHandle, s_quiet with {
            Lengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell)],
            Within = [(StyleRole.Chevron, new ViewStyle { Fills = Solid(s_inherited) })],
            States = [(StyleState.Hovered, ViewStyle.Unpainted), (StyleState.Focused, ViewStyle.Unpainted), (StyleState.Pressed, ViewStyle.Unpainted)],
        }),
        (StyleRole.Spinner, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_accent)),
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, new Metric.Icons(1f)), (StyleLength.Stroke, new Metric.Stems(2f))],
            States = [(StyleState.Busy, ViewStyle.Unpainted with {
                Fills = Seq<Material>(Material.Drawn.Validated(
                    """
                    uniform float2 size;
                    uniform float time;
                    layout(color) uniform half4 tint;
                    half4 main(float2 p) {
                        float2 c = p - size * 0.5;
                        float r = min(size.x, size.y) * 0.5;
                        half ring = half(1.0 - smoothstep(r * 0.12, r * 0.12 + 1.0, abs(length(c) - r * 0.72)));
                        half tail = half(fract(atan(c.y, c.x) * 0.15915494 - time));
                        half a = tint.a * ring * tail;
                        return half4(tint.rgb * a, a);
                    }
                    """,
                    colors: HashMap(("tint", s_inherited))).ThrowIfFail()),
            })],
        }),
        (StyleRole.Selection, new ViewStyle { Fills = Solid(s_accent with { Alpha = new Fraction(0.3f) }) }),
        (StyleRole.FocusRing, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_accent)),
            Lengths = [(StyleLength.Stroke, new Metric.Stems(2f))],
            States = [(StyleState.Inactive, new ViewStyle { Strokes = Seq<Stroke>() })],
        }),
        (StyleRole.Label, new ViewStyle { Type = TypeRole.Label, Lengths = [(StyleLength.Gap, Gap.Row)], States = s_edits + s_signaled }),
        (StyleRole.Title, ViewStyle.Unpainted with { Type = TypeRole.Title }),
        (StyleRole.Headline, ViewStyle.Unpainted with { Type = TypeRole.Heading }),
        (StyleRole.Caption, s_quiet with { Type = TypeRole.Note, States = s_signaled }),
        (StyleRole.Placeholder, s_quiet),
        (StyleRole.Quiet, s_quiet),
        (StyleRole.Code, ViewStyle.Unpainted with { Type = TypeRole.Code }),
        (StyleRole.OverlayCaption, ViewStyle.Unpainted with { Text = s_strong, Face = new TextFace { Background = s_ground with { Alpha = new Fraction(0.6f) } } }),
        (StyleRole.Keycap, s_quiet with { Fills = Solid(s_fill), Type = TypeRole.Value }),
        (StyleRole.Badge, ViewStyle.Unpainted with {
            Fills = Solid(s_accent),
            Text = s_onAccent,
            Face = s_semiBold,
            Type = TypeRole.Note,
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, new Metric.Gaps(Gap.Row, 2f)), (StyleLength.Inset, Gap.Row)],
        }),
        (StyleRole.Mark, ViewStyle.Unpainted with { Face = Marked(new ColorValue.Hue(PaletteHue.Warning)),
            States = Signals(static signal => new ViewStyle { Face = Marked(signal) }) }),
        (StyleRole.Emphasis, ViewStyle.Unpainted with { Face = s_italic }),
        (StyleRole.Strong, ViewStyle.Unpainted with { Face = s_semiBold }),
        (StyleRole.Link, ViewStyle.Unpainted with { Text = s_accent, Face = new TextFace { Underline = UnderlineStyle.Gapped } }),
        (StyleRole.Stat, ViewStyle.Unpainted with { Type = TypeRole.Figure, States = s_signaled }),
        (StyleRole.ListRow, new ViewStyle {
            Fills = Seq<Material>(),
            Lengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell), (StyleLength.Gap, Gap.Cell)],
            States = (s_tones + s_picked + s_edits + s_signaled + s_reached).AddOrUpdate(StyleState.Refused, s_refused),
        }),
        (StyleRole.FieldRow, ViewStyle.Unpainted with {
            Within = [(StyleRole.Chevron, new ViewStyle { Opacity = Fraction.MinValue, States = [(StyleState.Changed, s_visible)] })],
            States = s_reached.Add(StyleState.Changed, new ViewStyle { Within = [(StyleRole.Chevron, s_visible)] }),
        }),
        (StyleRole.Sentence, ViewStyle.Unpainted with {
            Type = TypeRole.Prose,
            Within = toHashMap(Seq(StyleRole.Field, StyleRole.Button).Map(static role => (role, ViewStyle.Unpainted with {
                Type = TypeRole.Prose, Face = new TextFace { Underline = UnderlineStyle.Gapped },
                Lengths = [(StyleLength.Inset, s_none), (StyleLength.Extent, s_none)],
                States = [(StyleState.Disabled, new ViewStyle { Face = new TextFace { Underline = UnderlineStyle.None } })],
            }))),
        }),
        (StyleRole.Cell, new ViewStyle {
            Fills = Seq<Material>(),
            Type = TypeRole.Value,
            Lengths = s_controlLengths,
            States = s_tones + s_picked + s_edits + s_signaled,
        }),
        (StyleRole.Gutter, new ViewStyle {
            Fills = Solid(s_fill),
            Text = s_soft,
            Type = TypeRole.Note,
            Lengths = [(StyleLength.Inset, Gap.Row), (StyleLength.Gap, Gap.Row)],
            States = [(StyleState.Chosen, new ViewStyle { Text = s_strong })],
        }),
        (StyleRole.Line, new ViewStyle {
            Type = TypeRole.Value,
            Lengths = [(StyleLength.Extent, Gap.Inset), (StyleLength.Inset, Gap.Row)],
            States = Signals(static signal => new ViewStyle { Fills = Solid(signal with { Alpha = new Fraction(0.16f) }) }) + HashMap((StyleState.Chosen, s_nested)),
        }),
        (StyleRole.Lane, new ViewStyle {
            Lengths = [(StyleLength.Extent, s_tall), (StyleLength.Inset, Gap.Row), (StyleLength.Gap, Gap.Row)],
            States = s_tones + HashMap((StyleState.Chosen, new ViewStyle { Fills = Solid(new ColorValue.Fill(StyleState.Hovered)) })),
            Within = [(StyleRole.Card, s_nested with { Lengths = [(StyleLength.Inset, Gap.Row), (StyleLength.Gap, Gap.Row)] })],
        }),
        (StyleRole.Port, ViewStyle.Unpainted with {
            Fills = Solid(s_data),
            Strokes = Seq(new Stroke(s_ground)),
            Shape = s_pill,
            Lengths = [(StyleLength.Extent, Gap.Inner), (StyleLength.Reach, Gap.Row), (StyleLength.Stroke, new Metric.Stems(1.5f))],
            States = Emphasized(s_ringed),
        }),
        (StyleRole.Wire, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_data)),
            Lengths = [(StyleLength.Stroke, new Metric.Stems(2f)), (StyleLength.Reach, Gap.Row)],
            States = Emphasized(s_ringed with { Lengths = [(StyleLength.Stroke, new Metric.Stems(2.5f))] }),
        }),
        (StyleRole.Group, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Inset, Gap.Inner),
            (StyleLength.Gap, Gap.Cell)], States = [(StyleState.Chosen, s_ringed)] }),
        (StyleRole.Grid, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_mark) { Cap = SKStrokeCap.Butt }) }),
        (StyleRole.GridFine, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_fill) { Cap = SKStrokeCap.Butt }) }),
        (StyleRole.Trace, new ViewStyle { Lengths = [(StyleLength.Stroke, new Metric.Stems(1.5f))] }),
        (StyleRole.Series, new ViewStyle { Fills = Solid(s_data), Lengths = [(StyleLength.Stroke, new Metric.Stems(1.5f))], States = [(StyleState.Highlighted, s_ringed)] }),
        (StyleRole.Tick, s_quiet with { Type = TypeRole.Note, Lengths = [(StyleLength.Gap, Gap.Row)] }),
        (StyleRole.Legend, ViewStyle.Unpainted with { Lengths = [(StyleLength.Extent, Gap.Inner)] }),
        (StyleRole.Crosshair, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(s_strong with { Alpha = Fraction.Half }) { Cap = SKStrokeCap.Butt }) }),
        (StyleRole.Readout, ViewStyle.Unpainted with {
            Fills = Solid(s_ground with { Alpha = new Fraction(0.85f) }),
            Text = s_strong,
            Type = TypeRole.Value,
            Lengths = [(StyleLength.Inset, Gap.Row), (StyleLength.Radius, new Metric.Controls(1f / 6f))],
            States = s_signaled,
        }),
        (StyleRole.Icon, ViewStyle.Unpainted with { Fills = Solid(s_inherited) }),
        (StyleRole.Well, new ViewStyle {
            Clip = Clipping.Content,
            Fills = Solid(s_dark),
            Strokes = Seq(new Stroke(s_dark with { Alpha = Fraction.Half })),
            Text = s_wellText,
            Lengths = [
                (StyleLength.Extent, new Metric.Controls(3f / 4f)),
                (StyleLength.Reach, Gap.Cell),
                (StyleLength.Inset, new Metric.Controls(0.3f)),
                (StyleLength.Gap, Gap.Row),
                (StyleLength.Radius, new Metric.Controls(1f / 8f)),
            ],
            Within = [
                (StyleRole.Field, new ViewStyle { Fills = Solid(s_light with { Alpha = new Fraction(0.16f) }),
                    Strokes = Seq(new Stroke(s_light with { Alpha = new Fraction(0.2f) })), Text = s_wellText }),
                (StyleRole.Handle, new ViewStyle { Fills = Solid(s_dark), Strokes = Seq(new Stroke(s_light with { Alpha = new Fraction(0.75f) })),
                    Text = s_wellText, States = Between(s_dark, s_light) }),
                (StyleRole.Grid, Ruled(new Fraction(0.2f), new Fraction(0.4f))),
                (StyleRole.GridFine, Ruled(new Fraction(0.08f), new Fraction(0.2f))),
                (StyleRole.Trace, new ViewStyle {
                    Fills = Solid(s_light with { Alpha = new Fraction(0.25f) }),
                    Strokes = Seq(new Stroke(s_light with { Alpha = new Fraction(0.75f) })),
                    Blend = Blenders.Plus,
                }),
                (StyleRole.Series, new ViewStyle {
                    Fills = Solid(s_data with { Alpha = new Fraction(0.75f) }),
                    Strokes = Seq(new Stroke(s_data)),
                    Blend = Blenders.Plus,
                    States = [
                        (StyleState.Highlighted, s_ringed),
                        (StyleState.WithoutColor, new ViewStyle {
                            Strokes = Seq(new Stroke(s_data) {
                                Patterns = [[PathEffect.Dash.Validated([4f, 2f, 1f, 2f]).ThrowIfFail()], [],
                                    [PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail()], [PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail()]],
                            }),
                        }),
                    ],
                }),
                (StyleRole.Selection, new ViewStyle { Fills = Solid(s_light with { Alpha = new Fraction(0.39f) }) }),
                (StyleRole.Card, new ViewStyle { Text = s_strong, Lengths = [(StyleLength.Inset, s_none), (StyleLength.Extent, s_control)] }),
                (StyleRole.Label, ViewStyle.Unpainted with { Text = s_wellText, Type = TypeRole.Value }),
            ],
        }),
    ]);

    private static readonly HashSet<StyleRole> s_quietIcons =
        [StyleRole.Chevron, StyleRole.Dismiss, StyleRole.Magnifier, StyleRole.Overflow, StyleRole.Pin, StyleRole.Sorter, StyleRole.Grip];

    private static readonly HashMap<StyleState, ViewStyle> s_disabledIcon = [(StyleState.Disabled, new ViewStyle { Fills = Solid(s_soft) })];
    private static readonly HashMap<StyleRole, HashMap<StyleState, ViewStyle>> s_iconAdjustments = [
        (StyleRole.Chevron, [(StyleState.Chosen, new ViewStyle { Turn = 90f })]),
        (StyleRole.Checkmark, [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_inherited) }), (StyleState.Mixed, new ViewStyle { Fills = Solid(s_inherited) })]),
        (StyleRole.Pin, [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_accent) })]),
        (StyleRole.Visibility, s_disabledIcon),
        (StyleRole.Lock, s_disabledIcon),
        (StyleRole.Status, Signals(static signal => new ViewStyle { Fills = Solid(signal) })),
        (StyleRole.Sorter, [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_inherited) }),
            (StyleState.Descending, new ViewStyle { Fills = Solid(s_inherited), Turn = 180f })]),
    ];

    internal static StyleSheet WithIcons(IconFamily icons)
        => s_structural.Combine(new StyleSheet(toHashMap(toSeq(icons.Glyphs.Keys).Concat(IconFamily.Lucide.Glyphs.Keys)
            .Distinct().Select(role => (role, IconStyle(icons, role))))));

    private static ViewStyle IconStyle(IconFamily icons, StyleRole role) {
        ColorValue color = s_quietIcons.Contains(role) ? s_soft : role == StyleRole.Status ? s_accent : s_inherited;
        HashMap<StyleState, ViewStyle> adjustments = s_iconAdjustments.Find(role).IfNone([]);
        Option<IconGlyph> glyph = icons.Glyphs.Find(role);
        return ViewStyle.Unpainted with {
            Shape = glyph.Map<Shape>(icon => new Shape.Icon(icons.Set, icon.Outline)),
            Fills = role == StyleRole.Checkmark ? Seq<Material>() : Solid(color),
            States = toHashMap(glyph.Map(static icon => icon.States.Keys.ToSeq()).IfNone([])
                .Concat(adjustments.Keys).Distinct().Select(state => {
                    ViewStyle basis = adjustments.Find(state).IfNone(ViewStyle.Empty);
                    Option<Shape> shape = glyph.Bind(icon => icon.States.Find(state)).Map<Shape>(outline => new Shape.Icon(icons.Set, outline));
                    return (state, shape.IsNone ? basis : ViewStyle.Unpainted.Combine(basis with { Shape = shape, Fills = basis.Fills || Solid(color) }));
                })),
        };
    }

    internal static StyleSheet Hueless { get; } = new([
        (StyleRole.Accent, s_inked),
        (StyleRole.Button, new ViewStyle { States = [(StyleState.Chosen, s_inked), (StyleState.Primary, s_inked)] }),
        (StyleRole.Tab, s_chosenInked),
        (StyleRole.Toggle, new ViewStyle { States = Checked(s_inked) }),
        (StyleRole.Switch, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_strong) })] }),
        (StyleRole.Segment, new ViewStyle { Within = [(StyleRole.Button, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Text = s_onInk })] })] }),
        (StyleRole.ChosenFill, new ViewStyle { Fills = Solid(s_strong) }),
        (StyleRole.Chip, s_chosenInked),
        (StyleRole.ListRow, s_chosenInked),
        (StyleRole.Cell, s_chosenInked),
        (StyleRole.Indicator, new ViewStyle { Fills = Solid(s_strong) }),
        (StyleRole.Badge, s_inked),
        (StyleRole.Field, new ViewStyle { Within = [(StyleRole.Span, new ViewStyle { Fills = Solid(s_pressed) })] }),
        (StyleRole.Selection, new ViewStyle { Fills = Solid(s_pressed) }),
        (StyleRole.Divider, new ViewStyle { Fills = Seq<Material>() }),
        (StyleRole.FocusRing, new ViewStyle { Strokes = Seq(new Stroke(s_strong)) }),
        (StyleRole.Spinner, new ViewStyle { Strokes = Seq(new Stroke(s_strong)) }),
        (StyleRole.Link, new ViewStyle { Text = s_strong }),
        (StyleRole.Pin, new ViewStyle { States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_strong) })] }),
    ]);

    // --- [ROWS]

    private static Seq<Material> Solid(ColorValue color) => [new Material.Solid(color)];

    private static TextFace Marked(ColorValue signal) => new() { Background = signal with { Alpha = new Fraction(0.4f) } };

    private static ViewStyle Ruled(Fraction resting, Fraction enhanced)
        => ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_light with { Alpha = resting }) { Cap = SKStrokeCap.Butt }),
            States = [(StyleState.MoreContrast, new ViewStyle { Strokes = Seq(new Stroke(s_light with { Alpha = enhanced }) { Cap = SKStrokeCap.Butt }) })],
        };

    private static HashMap<StyleState, ViewStyle> Between(ColorValue start, ColorValue end)
        => toHashMap(Seq((Tone: StyleState.Hovered, Amount: new Fraction(0.16f)), (Tone: StyleState.Pressed,
            Amount: new Fraction(0.24f)), (Tone: StyleState.Dragged, Amount: new Fraction(0.24f)))
            .Map(step => (step.Tone, new ViewStyle { Fills = Solid(new ColorValue.Mixed(start, end, step.Amount) { Space = ColourSpace.Rgb }) })));

    private static HashMap<StyleState, ViewStyle> Checked(ViewStyle style) => toHashMap(Seq(StyleState.Chosen, StyleState.Mixed).Map(state => (state, style with { Strokes = Seq<Stroke>() })));

    private static HashMap<StyleState, ViewStyle> Emphasized(ViewStyle style) => [(StyleState.Chosen, style), (StyleState.Highlighted, style)];

    private static HashMap<StyleState, ViewStyle> Signals(Func<ColorValue, ViewStyle> style)
        => toHashMap(Seq((State: StyleState.Good, Hue: PaletteHue.Good), (State: StyleState.Warning, Hue: PaletteHue.Warning), (State: StyleState.Refused, Hue: PaletteHue.Failed))
            .Map(signal => (signal.State, style(new ColorValue.Hue(signal.Hue)))));
}
