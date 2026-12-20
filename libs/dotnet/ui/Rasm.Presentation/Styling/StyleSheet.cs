using System.Diagnostics.CodeAnalysis;
using System.Runtime.Intrinsics;
using BitFaster.Caching.Lru;
using IconPacks.Lucide;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Rasm.Presentation.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.Presentation.Styling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StyleState {
    public static readonly StyleState Rest = new(tone: true, inherited: false);
    public static readonly StyleState Hovered = new(tone: true, inherited: false);
    public static readonly StyleState Pressed = new(tone: true, inherited: false);
    public static readonly StyleState Dragged = new(tone: true, inherited: false);
    public static readonly StyleState Disabled = new(tone: true, inherited: true);
    public static readonly StyleState Muted = new(tone: false, inherited: true);

    public static readonly StyleState Chosen = new(tone: false, inherited: false);
    public static readonly StyleState Changed = new(tone: false, inherited: false);
    public static readonly StyleState Mixed = new(tone: false, inherited: false);
    public static readonly StyleState Busy = new(tone: false, inherited: false);
    public static readonly StyleState Refused = new(tone: false, inherited: false);
    public static readonly StyleState Focused = new(tone: false, inherited: false);
    public static readonly StyleState FocusWithin = new(tone: false, inherited: false);
    public static readonly StyleState HoverWithin = new(tone: false, inherited: false);
    public static readonly StyleState Inactive = new(tone: false, inherited: false);

    public static readonly StyleState Highlighted = new(tone: false, inherited: false);
    public static readonly StyleState Primary = new(tone: false, inherited: false);
    public static readonly StyleState Destructive = new(tone: false, inherited: false);
    public static readonly StyleState Pending = new(tone: false, inherited: false);
    public static readonly StyleState Descending = new(tone: false, inherited: false);
    public static readonly StyleState Good = new(tone: false, inherited: false);
    public static readonly StyleState Warning = new(tone: false, inherited: false);
    public static readonly StyleState Borderless = new(tone: false, inherited: true);
    public static readonly StyleState Compact = new(tone: false, inherited: true);

    public static readonly StyleState Dark = new(tone: false, inherited: false);
    public static readonly StyleState MoreContrast = new(tone: false, inherited: false);
    public static readonly StyleState LessTransparency = new(tone: false, inherited: false);
    public static readonly StyleState LessMotion = new(tone: false, inherited: false);
    public static readonly StyleState WithoutColor = new(tone: false, inherited: false);

    public bool Tone { get; }
    internal bool Inherited { get; }
}

public sealed record Phase(StyleState Tone, HashSet<StyleState> Marks) {
    public static Phase Of(HashSet<StyleState> states)
        => new(toSeq(StyleState.Items).Filter(state => state.Tone && states.Contains(state)).Last.IfNone(StyleState.Rest), states.Filter(static state => !state.Tone));

    public bool Has(StyleState state) => Tone == state || Marks.Contains(state);
}

public enum Clipping { None, Content }

public enum StackingOrder { Forward, Reverse }

public sealed record ViewStyle : Monoid<ViewStyle> {
    public static ViewStyle Empty { get; } = new();

    public static ViewStyle Unpainted { get; } = new() { Fills = Seq<Material>(), Strokes = Seq<Stroke>() };

    [SetsRequiredMembers]
    public ViewStyle() { }

    private ViewStyle(Unit _) { }

    public required Option<Clipping> Clip { get; init; }
    public required Option<StackingOrder> Order { get; init; }
    public required Option<Seq<Material>> Fills { get; init; }
    public required Option<Seq<Stroke>> Strokes { get; init; }
    public required Option<ColorValue> Text { get; init; }
    public required Option<TypeRole> Type { get; init; }
    public required TextFace Face { get; init; } = TextFace.Empty;
    public required Option<Seq<Shadow>> Shadows { get; init; }
    public required Option<Seq<Filter>> Filters { get; init; }
    public required Option<Seq<ColorValue>> Palette { get; init; }
    public required Option<ColorRamp> Scale { get; init; }
    public required Option<Shape> Shape { get; init; }
    public required Option<CornerCurve> Curve { get; init; }
    public required Option<Backdrop> Backdrop { get; init; }
    public required Option<SKBlender> Blend { get; init; }
    public required Option<TimingCurve> Transition { get; init; }
    public required Option<float> Turn { get; init; }
    public required Option<Fraction> Opacity { get; init; }
    public required Option<Factor> Aspect { get; init; }
    public required HashMap<StyleLength, Metric> Lengths { get; init; }
    public required HashMap<StyleState, ViewStyle> States { get; init; }
    public required HashMap<StyleRole, ViewStyle> Within { get; init; }

    public ViewStyle Combine(ViewStyle rhs)
        => new(unit) {
            Clip = rhs.Clip | Clip,
            Order = rhs.Order | Order,
            Fills = rhs.Fills | Fills,
            Strokes = rhs.Strokes | Strokes,
            Text = rhs.Text | Text,
            Type = rhs.Type | Type,
            Face = Face.Combine(rhs.Face),
            Shadows = rhs.Shadows | Shadows,
            Filters = rhs.Filters | Filters,
            Palette = rhs.Palette | Palette,
            Scale = rhs.Scale | Scale,
            Shape = rhs.Shape | Shape,
            Curve = rhs.Curve | Curve,
            Backdrop = rhs.Backdrop | Backdrop,
            Blend = rhs.Blend | Blend,
            Transition = rhs.Transition | Transition,
            Turn = rhs.Turn | Turn,
            Opacity = rhs.Opacity | Opacity,
            Aspect = rhs.Aspect | Aspect,
            Lengths = Lengths.Union(rhs.Lengths, Merge: static (_, _, over) => over),
            States = States.Union(rhs.States, Merge: static (_, under, over) => under.Combine(over)),
            Within = Within.Union(rhs.Within, Merge: static (_, under, over) => under.Combine(over)),
        };
}

[SmartEnum]
public sealed partial class StyleLength {
    public static readonly StyleLength Extent = new(inherited: false, @default: None);
    public static readonly StyleLength Measure = new(inherited: false, @default: None);
    public static readonly StyleLength Reach = new(inherited: false, @default: None);
    public static readonly StyleLength Inset = new(inherited: false, @default: None);
    public static readonly StyleLength Gap = new(inherited: false, @default: None);
    public static readonly StyleLength Radius = new(inherited: false, @default: None);
    public static readonly StyleLength Stroke = new(inherited: false, @default: new Metric.Stems(1f));
    public static readonly StyleLength Icon = new(inherited: true, @default: new Metric.Icons(1f));
    public static readonly StyleLength Spacing = new(inherited: false, @default: new Metric.Controls(4f / 3f));
    public static readonly StyleLength Slop = new(inherited: false, @default: new Metric.Gaps(Styling.Gap.Row));
    public static readonly StyleLength EdgeFade = new(inherited: false, @default: None);

    internal bool Inherited { get; }

    public Option<Metric> Default { get; }
}

[SmartEnum]
public sealed partial class Channel {
    public static readonly Channel Fill = new(inherited: false);
    public static readonly Channel Stroke = new(inherited: false);
    public static readonly Channel Text = new(inherited: true);

    internal bool Inherited { get; }
}

public sealed record IconGlyph(Shape.Outlined Outline) {
    public HashMap<StyleState, Shape.Outlined> States { get; init; }

    public static IconGlyph Of(string pathData) => new(Shape.Outlined.Validated(pathData).ThrowIfFail());
}

public sealed record IconFamily(IconSet Set, HashMap<StyleRole, IconGlyph> Glyphs) {
    public static IconFamily Lucide { get; } = new(IconSet.Lucide, [
        (StyleRole.Chevron, IconGlyph.Of(Regular.ChevronRight)),
        (StyleRole.Checkmark, IconGlyph.Of(Regular.Check) with { States = [(StyleState.Mixed, Shape.Outlined.Validated(Regular.Minus).ThrowIfFail())] }),
        (StyleRole.Dismiss, IconGlyph.Of(Regular.X)),
        (StyleRole.Magnifier, IconGlyph.Of(Regular.Search)),
        (StyleRole.Add, IconGlyph.Of(Regular.Plus)),
        (StyleRole.Subtract, IconGlyph.Of(Regular.Minus)),
        (StyleRole.Overflow, IconGlyph.Of(Regular.Ellipsis)),
        (StyleRole.Revert, IconGlyph.Of(Regular.Undo2)),
        (StyleRole.Pin, IconGlyph.Of(Regular.Pin)),
        (StyleRole.Visibility, IconGlyph.Of(Regular.Eye) with { States = [(StyleState.Disabled, Shape.Outlined.Validated(Regular.EyeOff).ThrowIfFail())] }),
        (StyleRole.Lock, IconGlyph.Of(Regular.Lock) with { States = [(StyleState.Disabled, Shape.Outlined.Validated(Regular.LockOpen).ThrowIfFail())] }),
        (StyleRole.Status, IconGlyph.Of(Regular.Info) with {
            States = [
                (StyleState.Good, Shape.Outlined.Validated(Regular.CircleCheck).ThrowIfFail()),
                (StyleState.Warning, Shape.Outlined.Validated(Regular.TriangleAlert).ThrowIfFail()),
                (StyleState.Refused, Shape.Outlined.Validated(Regular.CircleX).ThrowIfFail()),
            ],
        }),
        (StyleRole.Sorter, IconGlyph.Of(Regular.ArrowUpDown) with {
            States = [
                (StyleState.Chosen, Shape.Outlined.Validated(Regular.ArrowUp).ThrowIfFail()),
                (StyleState.Descending, Shape.Outlined.Validated(Regular.ArrowUp).ThrowIfFail()),
            ],
        }),
        (StyleRole.Grip, IconGlyph.Of(Regular.GripVertical)),
    ]);

    public Option<Shape.Icon> ShapeFor(StyleRole role, Option<StyleState> state = default)
        => Glyphs.Find(role).Map(glyph => new Shape.Icon(Set, state.Bind(glyph.States.Find).IfNone(glyph.Outline)));

    public IconFamily Combine(IconFamily overrides)
        => new(overrides.Set, Glyphs.Union(overrides.Glyphs, Merge: static (_, under, over) => over with {
            States = under.States.Union(over.States, Merge: static (_, _, next) => next),
        }));
}

public sealed record StyleSheet(HashMap<StyleRole, ViewStyle> Styles) : Monoid<StyleSheet> {

    private static readonly FastConcurrentLru<IconFamily, StyleSheet> s_sheets = new(capacity: 16);

    public Seq<StyleRole> Roles => toSeq(Styles.Keys).Strict();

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

    public static StyleSheet Empty { get; } = new(HashMap<StyleRole, ViewStyle>());

    private static readonly StyleSheet s_structural = new([
        (StyleRole.Window, new ViewStyle { Fills = Solid(s_ground) }),
        (StyleRole.Accent, new ViewStyle { Fills = Solid(s_accent), Text = s_onAccent }),
        (StyleRole.Panel, new ViewStyle { Within = [(StyleRole.Card, s_nested)] }),
        (StyleRole.Toolbar, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Extent, s_tall), (StyleLength.Inset, Gap.Row), (StyleLength.Gap, s_halfRow)] }),
        (StyleRole.Strip, s_floating),
        (StyleRole.Actions, ViewStyle.Unpainted with { Opacity = Fraction.MinValue, States = [(StyleState.Chosen, s_visible)] }),
        (StyleRole.Header, new ViewStyle { Fills = Solid(s_fill), Type = TypeRole.Title, Lengths = [(StyleLength.Extent, s_tall),
            (StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Cell)] }),
        (StyleRole.Section, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Cell)] }),
        (StyleRole.TabList, new ViewStyle { Fills = Solid(s_fill), Lengths = [(StyleLength.Inset, s_halfRow), (StyleLength.Gap, s_halfRow)] }),
        (StyleRole.Switcher, ViewStyle.Unpainted),
        (StyleRole.Tab, new ViewStyle { Fills = Seq<Material>(), Text = s_soft, Lengths = [(StyleLength.Extent, s_tall),
            (StyleLength.Inset, Gap.Inner), (StyleLength.Gap, Gap.Cell)], States = s_tones + s_picked }),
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
            Lengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell), (StyleLength.Gap, Gap.Row)],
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
            Lengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell), (StyleLength.Gap, Gap.Row), (StyleLength.Slop, s_none)],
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
            Lengths = [(StyleLength.Extent, s_control), (StyleLength.Inset, Gap.Cell), (StyleLength.Gap, Gap.Row)],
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

    public static StyleSheet For(IconFamily icons)
        => s_sheets.GetOrAdd(icons, static family => s_structural.Combine(GlyphStyles(family)));

    public static StyleSheet Base { get; } = For(IconFamily.Lucide);

    private static StyleSheet GlyphStyles(IconFamily icons) {
        HashMap<StyleRole, ViewStyle> semantics = [
            (StyleRole.Chevron, Glyph(icons, StyleRole.Chevron, s_soft) with { States = [(StyleState.Chosen, new ViewStyle { Turn = 90f })] }),
            (StyleRole.Checkmark, Glyph(icons, StyleRole.Checkmark, s_inherited) with {
                Fills = Seq<Material>(),
                States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_inherited) }), (StyleState.Mixed, Glyph(icons, StyleRole.Checkmark, s_inherited, StyleState.Mixed))],
            }),
            (StyleRole.Dismiss, Glyph(icons, StyleRole.Dismiss, s_soft)),
            (StyleRole.Magnifier, Glyph(icons, StyleRole.Magnifier, s_soft)),
            (StyleRole.Add, Glyph(icons, StyleRole.Add, s_inherited)),
            (StyleRole.Subtract, Glyph(icons, StyleRole.Subtract, s_inherited)),
            (StyleRole.Overflow, Glyph(icons, StyleRole.Overflow, s_soft)),
            (StyleRole.Revert, Glyph(icons, StyleRole.Revert, s_inherited)),
            (StyleRole.Pin, Glyph(icons, StyleRole.Pin, s_soft) with { States = [(StyleState.Chosen, new ViewStyle { Fills = Solid(s_accent) })] }),
            (StyleRole.Visibility, Glyph(icons, StyleRole.Visibility, s_inherited) with { States = [(StyleState.Disabled, Glyph(icons, StyleRole.Visibility, s_soft, StyleState.Disabled))] }),
            (StyleRole.Lock, Glyph(icons, StyleRole.Lock, s_inherited) with { States = [(StyleState.Disabled, Glyph(icons, StyleRole.Lock, s_soft, StyleState.Disabled))] }),
            (StyleRole.Status, Glyph(icons, StyleRole.Status, s_accent) with {
                States = [
                    (StyleState.Good, Glyph(icons, StyleRole.Status, new ColorValue.Hue(PaletteHue.Good), StyleState.Good)),
                    (StyleState.Warning, Glyph(icons, StyleRole.Status, new ColorValue.Hue(PaletteHue.Warning), StyleState.Warning)),
                    (StyleState.Refused, Glyph(icons, StyleRole.Status, s_failed, StyleState.Refused)),
                ],
            }),
            (StyleRole.Sorter, Glyph(icons, StyleRole.Sorter, s_soft) with {
                States = [
                    (StyleState.Chosen, Glyph(icons, StyleRole.Sorter, s_inherited, StyleState.Chosen)),
                    (StyleState.Descending, Glyph(icons, StyleRole.Sorter, s_inherited, StyleState.Descending) with { Turn = 180f }),
                ],
            }),
            (StyleRole.Grip, Glyph(icons, StyleRole.Grip, s_soft)),
        ];
        HashMap<StyleRole, ViewStyle> extra = toHashMap(toSeq(icons.Glyphs.Keys)
            .Filter(role => !semantics.ContainsKey(role))
            .Map(role => (role, Glyph(icons, role, s_inherited))));
        return new(semantics.Union(extra, Merge: static (_, declared, _) => declared));
    }

    public static StyleSheet Hueless { get; } = new([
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

    // --- [MONOID]

    public StyleSheet Combine(StyleSheet rhs) => new(Styles.Union(rhs.Styles, Merge: static (_, under, over) => under.Combine(over)));

    // --- [ROWS]

    private static Seq<Material> Solid(ColorValue color) => [new Material.Solid(color)];

    private static TextFace Marked(ColorValue signal) => new() { Background = signal with { Alpha = new Fraction(0.4f) } };

    private static ViewStyle Glyph(IconFamily icons, StyleRole role, ColorValue color, Option<StyleState> state = default)
        => ViewStyle.Unpainted with { Shape = icons.ShapeFor(role, state).Map(static Shape (icon) => icon), Fills = Solid(color) };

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
