using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Media;
using Rasm.Presentation.Typography;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Theme;
using SkiaSharp;
using Wacton.Unicolour;
using static Rasm.RhinoCommon.Widgets.WidgetStyleSheet;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WidgetRole {
    public static readonly WidgetRole Handle = new(ViewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(8.4d), Fill = Some<WidgetPaint>(Ground), Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.75d),
        OccludedOpacity = 1d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(10.8d), WidthFactor = 1d }),
            (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(12.4d), WidthFactor = 1d, Fill = Some<WidgetPaint>(Feedback) }),
            (WidgetStyleState.Faulted, new WidgetStyle { Extent = Some<Scalar>(12.4d), Fill = Some<WidgetPaint>(Refused) })),
    }));
    public static readonly WidgetRole Edge = new(ViewportStates.Combine(new WidgetStyle {
        Width = Some<Scalar>(2.2d), Cover = 1.2d, PickboxRadius = 8d, OccludedOpacity = 0.30d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Stroke = Some<WidgetPaint>(Ink), WidthFactor = 1d }),
            (WidgetStyleState.Pressed, new WidgetStyle { Stroke = Some<WidgetPaint>(Ink), WidthFactor = 1d }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(2.2d) })),
    }));
    public static readonly WidgetRole Rail = new(Along(1.4d, 0.95d) with { Cover = 2.5d });
    public static readonly WidgetRole Stop = new(Along(2d, 0.95d));
    public static readonly WidgetRole Travel = new(Along(3.2d, 1d));
    public static readonly WidgetRole Landmark = new(Along(1.7d, 1d) with { Stroke = Some<WidgetPaint>(Ink), Reveal = WidgetReveal.Engaged });
    public static readonly WidgetRole Caught = new(Along(2.6d, 1d) with {
        Stroke = Some<WidgetPaint>(Captured),
        Ink = Some<WidgetPaint>(Captured),
        Fill = Tint(Ground, 0.80d),
        FontSize = Some<Scalar>(11.5d),
        Weight = Font.FontWeight.Semibold,
        Corners = Corners.Round(3f).ThrowIfFail(),
        Inset = new Vector2d(4.5d, 2d),
        Gap = 11d,
    });
    public static readonly WidgetRole Axis = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 1d });
    public static readonly WidgetRole Line = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.5d), Cover = 0.5d, OccludedOpacity = 0.30d });
    public static readonly WidgetRole Trace = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1d), Cover = 0.5d, OccludedOpacity = 0.30d });
    public static readonly WidgetRole Guide = new(Trace.Style with { Dash = (5d, 4d), Width = Some<Scalar>(1.1d), Cover = 0.35d, Opacity = Some<Scalar>(0.62d) });
    public static readonly WidgetRole Sweep = new(ViewportStates.Combine(new WidgetStyle {
        Fill = Tint(Ink, 0.16d), OccludedOpacity = 0.30d, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Tint(Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(ViewportStates with { Stroke = Some<WidgetPaint>(Feedback), Width = Some<Scalar>(1d) });
    public static readonly WidgetRole Tick = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.2d), OccludedOpacity = 0.30d });
    public static readonly WidgetRole TickLabel = new(Lettered(10.5d) with { Opacity = Some<Scalar>(0.72d), Gap = 3d });
    public static readonly WidgetRole Label = new(Lettered(11.5d) with { Gap = 11d });
    public static readonly WidgetRole Measure = new(Lettered(11.5d) with { Gap = 5d });
    public static readonly WidgetRole Content = new(new WidgetStyle { Ink = Some<WidgetPaint>(Ink), Reveal = WidgetReveal.Always, OccludedOpacity = 1d, HaloWidth = 0d });
    public static readonly WidgetRole Tile = new(Lettered(11.5d).Combine(new WidgetStyle {
        Fill = Tint(Ink, 0.07d), Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.6d), HaloWidth = 0d, Reveal = WidgetReveal.Always, OccludedOpacity = 1d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Fill = Tint(Ink, 0.24d), WidthFactor = 1d }),
            (WidgetStyleState.Selected, new WidgetStyle { Fill = Tint(Ink, 0.86d), Stroke = Some<WidgetPaint>(Ground), HaloWidth = 0d })),
    }));
    public static readonly WidgetRole Readout = new(FloatingStates);
    public static readonly WidgetRole Snap = new(ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(Tracking), Width = Some<Scalar>(1d), Dash = (3d, 3d), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d),
        Opacity = Some<Scalar>(0.45d),
        States = HashMap((WidgetStyleState.Selected, new WidgetStyle {
            Fill = Some<WidgetPaint>(Captured), Stroke = Some<WidgetPaint>(Captured), Halo = Some<WidgetPaint>(GroundHalo), Extent = Some<Scalar>(6d), Opacity = Some<Scalar>(1d),
        })),
    }));
    public static readonly WidgetRole Modified = new(ViewportStates with {
        Point = PointStyle.RoundControlPoint,
        Extent = Some(Scalar.PointSize),
        Width = Some<Scalar>(1d),
        OccludedOpacity = 0.30d,
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Modified),
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Modified),
    });
    public static readonly WidgetRole Marquee = new(ViewportStates with {
        Stroke = Some<WidgetPaint>(Setting(static () => AppearanceSettings.SelectionWindowStrokeColor)),
        Fill = Some<WidgetPaint>(Setting(static () => AppearanceSettings.SelectionWindowFillColor)),
        Width = Some<Scalar>(1d),
        OccludedOpacity = 1d,
    });
    public static readonly WidgetRole Candidate = new(ViewportStates with { Stroke = Some<WidgetPaint>(Setting(static () => AppearanceSettings.EditCandidateColor)) });
    public static readonly WidgetRole Falloff = new(ViewportStates with { Fill = Some<WidgetPaint>(WidgetStyleSheet.Falloff), OccludedOpacity = 0.30d });
    public static readonly WidgetRole Tooltip = new(FloatingStates with {
        Fill = Some<WidgetPaint>(Setting(static () => CursorTooltipSettings.BackgroundColor)),
        Ink = Some<WidgetPaint>(Setting(static () => CursorTooltipSettings.TextColor)),
    });
    internal WidgetStyle Style { get; }
}

[SmartEnum]
public sealed partial class WidgetStyleState {
    public static readonly WidgetStyleState Hover = new(rhino_style_state.hover);
    public static readonly WidgetStyleState Pressed = new(rhino_style_state.pressed);
    public static readonly WidgetStyleState Selected = new(rhino_style_state.selected);
    public static readonly WidgetStyleState Focused = new(rhino_style_state.focused);
    public static readonly WidgetStyleState Disabled = new(rhino_style_state.disabled);
    public static readonly WidgetStyleState Faulted = new(rhino_style_state.faulted);

    internal rhino_style_state Lowered { get; }
}

public sealed record WidgetReveal {
    public static readonly WidgetReveal Always = new(rhino_reveal.always, default);
    public static readonly WidgetReveal Engaged = new(rhino_reveal.engaged, default);
    public static readonly WidgetReveal Held = new(rhino_reveal.held, default);

    private WidgetReveal(rhino_reveal lowered, Interval approach) => (Lowered, Approach) = (lowered, approach);

    internal rhino_reveal Lowered { get; }

    internal Interval Approach { get; }

    public static WidgetReveal Near(double points) => Near(points * 0.4d, points);

    public static WidgetReveal Near(double fullOpacityWithin, double fadeOutAt) => new(rhino_reveal.near, new Interval(fullOpacityWithin, fadeOutAt));
}

public closed record WidgetPaint {

    // --- [CASES]

    public sealed record Fixed(ColorBinding Color) : WidgetPaint;

    public sealed record Hsv(Scalar Hue, Scalar Saturation, Scalar Value, Scalar Alpha) : WidgetPaint;

    public sealed record Ramp(Scalar At, Seq<GradientStop> Stops) : WidgetPaint;

    public sealed record Shifted(params Seq<ColorModifier> By) : WidgetPaint;

    // --- [CONVERSIONS]

    public static implicit operator WidgetPaint(ColorBinding color) => new Fixed(color);

    public static implicit operator WidgetPaint(Unicolour color) => new Fixed(new ColorBinding.Set(color));

    public static WidgetPaint Of(Bound<Unicolour> color) => new Hsv(color.Number(0), color.Number(1), color.Number(2), color.Number(3));

    // --- [MODIFIERS]

    internal Fin<WidgetPaint> Modified(ColorModifier modifier)
        => (this, modifier) switch {
            (Fixed { Color: var color }, _) => new Fixed(color.With(modifier)),
            (Hsv painted, ColorModifier.Mix { Toward: var toward, Amount: var amount }) => new Ramp(amount, [new GradientStop(0d, painted), new GradientStop(1d, toward)]),
            (Hsv painted, _) => Fault.Of(RhinoReason.Unsupported, (painted, modifier)),
            (Ramp painted, _) => painted.Stops
                .Traverse(stop => stop.Color.Match<Fin<GradientStop>>(
                    Left: binding => stop with { Color = binding.With(modifier) },
                    Right: hsv => Fault.Of(RhinoReason.Unsupported, (hsv, modifier))))
                .As()
                .Map(stops => (WidgetPaint)(painted with { Stops = stops })),
            (Shifted { By: var by }, _) => new Shifted(by.Add(modifier)),
        };
}

public sealed record GradientStop(Scalar Position, Either<ColorBinding, WidgetPaint.Hsv> Color) {
    public Option<StateEdit> Removed { get; init; }
}

public sealed record Gradient(ScalarPoint From, ScalarPoint To, GradientType Type, Seq<GradientStop> Stops) {
    public Scalar Repeat { get; init; } = 1d;
}

public sealed record WidgetShadow(Vector2d Offset, double Blur, double Alpha) {
    public Option<ColorBinding> Color { get; init; }
}

[SmartEnum]
public sealed partial class WidgetDepth {
    public static readonly WidgetDepth Visible = new(rhino_style_flags.visible);
    public static readonly WidgetDepth XRay = new(rhino_style_flags.xray);
    public static readonly WidgetDepth Overlay = new(rhino_style_flags.overlay);

    internal rhino_style_flags Lowered { get; }
}

public sealed record WidgetStyle : Monoid<WidgetStyle> {

    // --- [PAINTS]

    public Option<WidgetPaint> Stroke { get; init; }
    public Option<WidgetPaint> Fill { get; init; }
    public Option<WidgetPaint> Ink { get; init; }
    public Option<WidgetPaint> Halo { get; init; }
    public Option<WidgetPaint> Preview { get; init; }
    public Option<(float Position, float Thickness, float End)> Taper { get; init; }
    public Option<SKBlendMode> Blend { get; init; }
    public Option<WidgetShadow> Shadow { get; init; }
    public Option<Scalar> Opacity { get; init; }
    public Option<WidgetDepth> Depth { get; init; }
    public Option<double> OccludedOpacity { get; init; }
    public Option<(double On, double Off)> OccludedDash { get; init; }
    public Option<double> InactiveOpacity { get; init; }
    public Option<double> InactiveWidth { get; init; }
    public Option<double> GhostedOpacity { get; init; }
    public Option<double> Cover { get; init; }
    public Option<Interval> Fade { get; init; }
    public Option<WidgetReveal> Reveal { get; init; }

    // --- [SIZES]

    public Option<Scalar> Width { get; init; }
    public Option<double> WidthFactor { get; init; }
    public Option<double> HaloWidth { get; init; }
    public Option<(double On, double Off)> Dash { get; init; }
    public Option<Scalar> Extent { get; init; }
    public Option<Scalar> Inner { get; init; }
    public Option<Corners> Corners { get; init; }
    public Option<double> PickboxRadius { get; init; }
    public Option<Vector2d> Inset { get; init; }
    public Option<double> Gap { get; init; }
    public Option<PointStyle> Point { get; init; }
    public Option<float> PointRotation { get; init; }

    // --- [TEXT]

    public Option<string> Face { get; init; }
    public Option<Scalar> FontSize { get; init; }
    public Option<Font.FontWeight> Weight { get; init; }
    public Option<Font.FontStyle> Slant { get; init; }
    public Option<Font.FontStretch> Stretch { get; init; }
    public Option<double> Tracking { get; init; }
    public Option<bool> Uppercase { get; init; }

    internal static string DefaultFace(Option<Rasm.Presentation.Styling.SolvedTheme> theme)
        => theme.Bind(static held => held.Host.Face.Family).IfNone(static () => AppearanceSettings.DefaultFontFaceName);

    internal TextFace Typeface(string family)
        => new() {
            Family = Face.IfNone(family),
            Weight = Weight.Filter(static weight => weight is not Font.FontWeight.Unset).Map(static weight => (SKFontStyleWeight)(100 * (int)weight)),
            Width = Stretch.Filter(static stretch => stretch is not Font.FontStretch.Unset).Map(static stretch => (SKFontStyleWidth)(int)stretch),
            Italic = Slant.Filter(static slant => slant is not Font.FontStyle.Unset).Map(static slant => slant is not Font.FontStyle.Upright),
            LetterSpacing = Tracking.Map(static spacing => (float)spacing),
        };

    // --- [STATES]

    public Option<Rasm.Presentation.Styling.TimingCurve> Transition { get; init; }
    public Option<Rasm.Presentation.Styling.TimingCurve> Leave { get; init; }
    public HashMap<WidgetStyleState, WidgetStyle> States { get; init; }

    // --- [COMPOSITION]

    public static WidgetStyle Empty { get; } = new();

    public WidgetStyle Combine(WidgetStyle other)
        => (ReferenceEquals(this, Empty), ReferenceEquals(other, Empty)) switch {
            (_, true) => this,
            (true, _) => other,
            _ => new() {
                Stroke = other.Stroke | Stroke,
                Fill = other.Fill | Fill,
                Ink = other.Ink | Ink,
                Halo = other.Halo | Halo,
                Preview = other.Preview | Preview,
                Taper = other.Taper | Taper,
                Blend = other.Blend | Blend,
                Shadow = other.Shadow | Shadow,
                Opacity = other.Opacity | Opacity,
                Depth = other.Depth | Depth,
                OccludedOpacity = other.OccludedOpacity | OccludedOpacity,
                OccludedDash = other.OccludedDash | OccludedDash,
                InactiveOpacity = other.InactiveOpacity | InactiveOpacity,
                InactiveWidth = other.InactiveWidth | InactiveWidth,
                GhostedOpacity = other.GhostedOpacity | GhostedOpacity,
                Cover = other.Cover | Cover,
                Fade = other.Fade | Fade,
                Reveal = other.Reveal | Reveal,
                Width = other.Width | Width,
                WidthFactor = other.WidthFactor | WidthFactor,
                HaloWidth = other.HaloWidth | HaloWidth,
                Dash = other.Dash | Dash,
                Extent = other.Extent | Extent,
                Inner = other.Inner | Inner,
                Corners = other.Corners | Corners,
                PickboxRadius = other.PickboxRadius | PickboxRadius,
                Inset = other.Inset | Inset,
                Gap = other.Gap | Gap,
                Point = other.Point | Point,
                PointRotation = other.PointRotation | PointRotation,
                Face = other.Face | Face,
                FontSize = other.FontSize | FontSize,
                Weight = other.Weight | Weight,
                Slant = other.Slant | Slant,
                Stretch = other.Stretch | Stretch,
                Tracking = other.Tracking | Tracking,
                Uppercase = other.Uppercase | Uppercase,
                Transition = other.Transition | Transition,
                Leave = other.Leave | Leave,
                States = States.Union(other.States, Merge: static (_, under, over) => under.Combine(over)),
            },
        };
}

public sealed record WidgetStyleSheet(HashMap<(WidgetRole Role, Option<uint> Series), WidgetStyle> Styles) : Monoid<WidgetStyleSheet> {

    // --- [PAINTS]

    internal static ThemeKey PanelBackground { get; } = new ThemeKey.Entry(Zone.Content, nameof(ThemeZone.Background));
    internal static ColorBinding Ground { get; } = new ColorBinding.Inherit(new ThemeKey.Ground(), []);
    internal static ColorBinding GroundHalo { get; } = Ground.With(Alpha(0.7d));
    internal static ColorBinding PanelGround { get; } = new ColorBinding.Inherit(PanelBackground, []);
    public static ColorBinding Ink { get; } = Text(Legible(4.5d));
    internal static ColorBinding PanelInk { get; } = Text(new ColorModifier.Legible(PanelBackground, 4.5d));
    internal static ColorBinding Accent { get; } = Setting(static () => AppearanceSettings.SelectedObjectColor);
    internal static ColorBinding Feedback { get; } = Setting(static () => AppearanceSettings.FeedbackColor, Legible(3d));
    internal static ColorBinding Focus { get; } = Accent.With(Legible(3d));
    internal static ColorBinding Tracking { get; } = Setting(static () => AppearanceSettings.TrackingColor);
    public static ColorBinding Captured { get; } = Setting(static () => SmartTrackSettings.ActivePointColor);
    internal static ColorBinding Falloff { get; } = Setting(static () => SoftTransformSettings.FalloffColor);
    public static ColorBinding Refused { get; } = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 255d, 98d, 66d)).With(Legible(4d));
    internal static ColorBinding Modified { get; } = new ColorBinding.Inherit(new ThemeKey.Paint(PaintColor.ModifiedValueControlColor), [Legible(3d)]);

    internal static ColorBinding.Inherit Setting(System.Linq.Expressions.Expression<Func<System.Drawing.Color>> member, params Seq<ColorModifier> modifiers)
        => new(new ThemeKey.Setting(ColorSetting.Of(member)), modifiers);

    internal static ColorBinding Directed(Option<Axes> axis) => axis.Bind(static held => s_axes.Find(row => row.Axis == held)).Map(static row => row.Color).IfNone(Ink);

    private static readonly Seq<(Axes Axis, ColorBinding Color)> s_axes = [
        (Axes.X, Setting(static () => GumballSettings.XAxisColor, Legible(3d))),
        (Axes.Y, Setting(static () => GumballSettings.YAxisColor, Legible(3d))),
        (Axes.Z, Setting(static () => GumballSettings.ZAxisColor, Legible(3d))),
    ];

    private static ColorBinding.Inherit Text(ColorModifier legible) => new(new ThemeKey.Entry(Zone.Content, $"{nameof(ThemeZone.Text)}.{nameof(TextThemeElement.Enabled)}"), [legible]);

    private static ColorModifier.Legible Legible(double ratio) => new(new ThemeKey.Ground(), ratio);

    private static ColorModifier.Adjust Alpha(double alpha) => new(ColorChannel.Alpha, alpha);

    // --- [STATES]

    internal static Rasm.Presentation.Styling.TimingCurve ValueTransition { get; } = Over(150d);

    private static readonly Option<WidgetPaint> s_dimmed = Toward(Ground, 0.7d);

    private static readonly WidgetStyle s_states = new() {
        Transition = ValueTransition,
        States = HashMap(
            (WidgetStyleState.Disabled, new WidgetStyle { Fill = s_dimmed, Stroke = s_dimmed, Ink = s_dimmed, Halo = s_dimmed, Opacity = Some<Scalar>(0.48d) }),
            (WidgetStyleState.Faulted, new WidgetStyle { Stroke = Some<WidgetPaint>(Feedback), Dash = (3d, 2d), WidthFactor = 1.5d, Transition = Over(80d) })),
    };

    internal static WidgetStyle ViewportStates { get; } = s_states.Combine(new WidgetStyle {
        Halo = Some<WidgetPaint>(GroundHalo),
        HaloWidth = 1d,
        InactiveOpacity = 0.45d,
        InactiveWidth = 0.75d,
        GhostedOpacity = 0.42d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.5d, Transition = Over(120d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { WidthFactor = 1.5d, Stroke = Some<WidgetPaint>(Feedback), Transition = Over(80d) }),
            (WidgetStyleState.Selected, new WidgetStyle {
                Stroke = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, Accent, Ink)),
                Halo = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, GroundHalo, Accent)),
                HaloWidth = 2d,
                Transition = Over(120d),
            }),
            (WidgetStyleState.Focused, new WidgetStyle {
                Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Halo = Some<WidgetPaint>(Ground), Transition = Over(100d),
            })),
    });

    internal static WidgetStyle FloatingStates { get; } = s_states.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(PanelGround.With(Alpha(0.84d))),
        Ink = Some<WidgetPaint>(PanelInk),
        Corners = Corners.Round(4f).ThrowIfFail(),
        Inset = new Vector2d(9d, 5d),
        Gap = 12d,
        FontSize = Some<Scalar>(13d),
        Shadow = new WidgetShadow(new Vector2d(0d, 2d), Blur: 12d, Alpha: 0.34d),
        States = HashMap((WidgetStyleState.Faulted, new WidgetStyle { Stroke = Some<WidgetPaint>(Refused), Width = Some<Scalar>(1.5d) })),
    });

    internal static WidgetStyle Along(double width, double opacity)
        => ViewportStates.Combine(new WidgetStyle {
            Width = Some<Scalar>(width), Opacity = Some<Scalar>(opacity), OccludedOpacity = 0.30d, Reveal = WidgetReveal.Held,
            States = HashMap(
                (WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1d, Opacity = Some<Scalar>(0.5d) }),
                (WidgetStyleState.Pressed, new WidgetStyle { WidthFactor = 1d })),
        });

    internal static WidgetStyle Lettered(double size)
        => ViewportStates.Combine(new WidgetStyle {
            Ink = Some<WidgetPaint>(Ink), FontSize = Some<Scalar>(size), Fill = Tint(Ground, 0.80d), Corners = Corners.Round(3f).ThrowIfFail(), Inset = new Vector2d(4.5d, 2d),
            OccludedOpacity = 1d,
        });

    private static Rasm.Presentation.Styling.TimingCurve.Eased Over(double milliseconds) => new(NodaTime.Duration.FromMilliseconds(milliseconds), Rasm.Presentation.Styling.Easing.EaseOut);

    internal static Option<WidgetPaint> Toward(ColorBinding target, double amount) => Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(target, amount)));

    // --- [SHEETS]

    public static WidgetStyleSheet Empty { get; } = new(HashMap<(WidgetRole, Option<uint>), WidgetStyle>());

    public static WidgetStyleSheet Base => s_base((GumballSettings.TipLength, GumballSettings.TipWidth));

    private static readonly Func<(double Length, double Width), WidgetStyleSheet> s_base = memoUnsafe<(double Length, double Width), WidgetStyleSheet>(static tip =>
        new(toHashMap(
            toSeq(WidgetRole.Items).Map(role => Row(role, role == WidgetRole.Axis
                ? role.Style with { Extent = Some<Scalar>(tip.Length), Inner = Some<Scalar>(tip.Width) }
                : role.Style))
            + toSeq(Enum.GetValues<WidgetColor>())
                .Map(static (member, index) => Row(WidgetRole.Handle, Stroked(new ColorBinding.Inherit(new ThemeKey.Widget(member), [Legible(3d)])), (uint)index))
            + s_axes.Map(static (row, index) => Row(WidgetRole.Axis, Stroked(row.Color), (uint)index))
            + Seq(Row(WidgetRole.Marquee, Stroked(Setting(static () => AppearanceSettings.SelectionWindowCrossingStrokeColor)) with {
                Fill = Some<WidgetPaint>(Setting(static () => AppearanceSettings.SelectionWindowCrossingFillColor)),
            }, 1u)))));

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConcurrentDictionary<(WidgetRole Role, Option<uint> Series), WidgetStyle>> s_rows = [];

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConditionalWeakTable<WidgetStyleSheet, WidgetStyleSheet>> s_combined = [];

    internal WidgetStyle this[WidgetRole role, Option<uint> series] => s_rows.GetOrAdd(this, static _ => []).GetOrAdd((role, series), static (key, sheet) => sheet.Styled(key.Role, key.Series), this);

    private WidgetStyle Styled(WidgetRole role, Option<uint> series)
        => new WidgetStyle { Preview = Styles.Find((WidgetRole.Preview, Option<uint>.None)).Bind(static preview => preview.Stroke) }
            .Combine(Styles.Find((role, Option<uint>.None)).IfNone(WidgetStyle.Empty))
            .Combine(series.Bind(held => Styles.Find((role, Some(held)))).IfNone(WidgetStyle.Empty));

    public WidgetStyleSheet Combine(WidgetStyleSheet other)
        => (Styles.IsEmpty, other.Styles.IsEmpty) switch {
            (_, true) => this,
            (true, _) => other,
            _ => s_combined.GetOrAdd(this, static _ => []).GetOrAdd(other, over => new(Styles.Union(over.Styles, Merge: static (_, under, held) => under.Combine(held)))),
        };

    public WidgetStyleSheet Tinted(ColorBinding paint)
        => Combine(new WidgetStyleSheet(toHashMap(
            Seq(WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview)
                .Map(role => Row(role, Stroked(paint.With(Legible(3d)))))
            + Seq(Row(WidgetRole.TickLabel, new WidgetStyle { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, WidgetStyle style, Option<uint> series = default) => ((role, series), style);

    private static WidgetStyle Stroked(ColorBinding paint) => new() { Stroke = Some<WidgetPaint>(paint) };

    public static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));
}
