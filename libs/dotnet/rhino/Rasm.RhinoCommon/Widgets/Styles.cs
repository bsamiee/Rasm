using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Persistence;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Theme;
using Wacton.Unicolour;
using static Rasm.RhinoCommon.Widgets.WidgetStyleSheet;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WidgetRole {
    public static readonly WidgetRole Handle = new(ViewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize * 5d), Fill = Some<WidgetPaint>(Ground), Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 0.30d,
        States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Some<WidgetPaint>(Feedback) })),
    }));
    public static readonly WidgetRole Axis = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 1d });
    public static readonly WidgetRole Line = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.5d), OccludedOpacity = 0.30d });
    public static readonly WidgetRole Trace = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1d), OccludedOpacity = 0.30d });
    public static readonly WidgetRole Guide = new(Trace.Style with { Dash = (4d, 4d) });
    public static readonly WidgetRole Sweep = new(ViewportStates.Combine(new WidgetStyle {
        Fill = Tint(Ink, 0.16d), OccludedOpacity = 0.30d, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Tint(Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(ViewportStates with { Stroke = Some<WidgetPaint>(Feedback), Width = Some<Scalar>(1d) });
    public static readonly WidgetRole Tick = new(ViewportStates with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.25d), Halo = Tint(Ground, 0.75d), OccludedOpacity = 0.30d });
    public static readonly WidgetRole TickLabel = new(ViewportStates with {
        Ink = Some<WidgetPaint>(Ink),
        FontSize = Some<Scalar>(11d),
        Fill = Tint(Ground, 0.86d),
        Stroke = Tint(Ink, 0.12d),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(3d),
        Inset = new Vector2d(4d, 1d),
        Gap = 4d,
        OccludedOpacity = 0.30d,
    });
    public static readonly WidgetRole Readout = new(FloatingStates);
    public static readonly WidgetRole Snap = new(ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(Tracking), Width = Some<Scalar>(1d), Dash = (3d, 3d), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d), Opacity = Some<Scalar>(0.45d),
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
        Stroke = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowStrokeColor))),
        Fill = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowFillColor))),
        Width = Some<Scalar>(1d),
        OccludedOpacity = 1d,
    });
    public static readonly WidgetRole Candidate = new(ViewportStates with { Stroke = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.EditCandidateColor))) });
    public static readonly WidgetRole Falloff = new(ViewportStates with { Fill = Some<WidgetPaint>(WidgetStyleSheet.Falloff), OccludedOpacity = 0.30d });
    public static readonly WidgetRole Tooltip = new(FloatingStates with {
        Fill = Some<WidgetPaint>(Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.BackgroundColor))),
        Ink = Some<WidgetPaint>(Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.TextColor))),
    });
    public static readonly WidgetRole Panel = new(PanelStates with {
        Fill = Tint(Ground, 0.92d),
        Stroke = Tint(Ink, 0.14d),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(10d),
        Inset = new Vector2d(12d, 12d),
        Gap = 6d,
    });
    public static readonly WidgetRole Title = new(PanelStates with { FontSize = Some<Scalar>(13d), Weight = Font.FontWeight.Semibold });
    public static readonly WidgetRole Caption = new(PanelStates with { Ink = Tint(Ink, 0.72d) });
    public static readonly WidgetRole Section = new(Caption.Style with { FontSize = Some<Scalar>(11d) });
    public static readonly WidgetRole Field = new(PanelStates with {
        Fill = Some<WidgetPaint>(Ground.With(new ColorModifier.Mix(Ink, 0.06d))),
        Stroke = Tint(Ink, 0.14d),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(4d),
    });
    public static readonly WidgetRole Track = new(PanelStates with { Fill = Tint(Ink, 0.14d) });
    public static readonly WidgetRole Indicator = new(PanelStates.Combine(new WidgetStyle {
        Fill = Tint(Ink, 0.26d),
        States = HashMap((WidgetStyleState.Selected, new WidgetStyle { Fill = Tint(Ink, 0.38d) }), (WidgetStyleState.Pressed, new WidgetStyle { Fill = Tint(Ink, 0.38d) })),
    }));
    public static readonly WidgetRole Span = new(Indicator.Style with { Stroke = Some<WidgetPaint>(Ink), Width = Some<Scalar>(2d) });
    public static readonly WidgetRole Segment = new(PanelStates.Combine(new WidgetStyle {
        Fill = Tint(Ink, 0.21d), Corner = Some<Scalar>(3d), States = HashMap((WidgetStyleState.Selected, new WidgetStyle { Fill = Tint(Ink, 0.29d) })),
    }));
    public static readonly WidgetRole Button = new(PanelStates with { Fill = Tint(Ink, 0.21d), Corner = Some<Scalar>(4d) });
    public static readonly WidgetRole Primary = new(PanelStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ground), Corner = Some<Scalar>(4d),
        States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = Toward(Ground, 0.10d) }), (WidgetStyleState.Pressed, new WidgetStyle { Fill = Toward(Ground, 0.18d) })),
    }));

    internal WidgetStyle Style { get; }
}

[SmartEnum]
public sealed partial class WidgetStyleState {
    public static readonly WidgetStyleState Hover = new(rasm_rhino_style_state.hover);
    public static readonly WidgetStyleState Pressed = new(rasm_rhino_style_state.pressed);
    public static readonly WidgetStyleState Selected = new(rasm_rhino_style_state.selected);
    public static readonly WidgetStyleState Focused = new(rasm_rhino_style_state.focused);
    public static readonly WidgetStyleState Disabled = new(rasm_rhino_style_state.disabled);
    public static readonly WidgetStyleState Faulted = new(rasm_rhino_style_state.faulted);

    internal rasm_rhino_style_state Lowered { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetPaint {

    // --- [CASES]

    public sealed record Fixed(ColorBinding Color) : WidgetPaint;

    public sealed record Hsv(Scalar Hue, Scalar Saturation, Scalar Value, Scalar Alpha) : WidgetPaint;

    public sealed record Ramp(Scalar At, Seq<GradientStop> Stops) : WidgetPaint;

    public sealed record Shifted(params Seq<ColorModifier> By) : WidgetPaint;

    // --- [CONVERSIONS]

    public static implicit operator WidgetPaint(ColorBinding color) => new Fixed(color);

    public static implicit operator WidgetPaint(Unicolour color) => new Fixed(new ColorBinding.Set(color));

    public static WidgetPaint Of(Property<Unicolour> color) => new Hsv(color[0], color[1], color[2], color[3]);

    // --- [MODIFIERS]

    internal Fin<WidgetPaint> Modified(ColorModifier modifier)
        => Switch(
            modifier,
            @fixed: static (modifier, painted) => new Fixed(painted.Color.With(modifier)),
            hsv: static (modifier, painted) => modifier is ColorModifier.Mix(var toward, var amount)
                ? new Ramp(amount, [new GradientStop(0d, painted), new GradientStop(1d, toward)])
                : Fault.Of(RhinoReason.Unsupported, (painted, modifier)),
            ramp: static (modifier, painted) => painted.Stops
                .Traverse(stop => stop.Color.Match<Fin<GradientStop>>(Left: binding => stop with { Color = binding.With(modifier) }, Right: hsv => Fault.Of(RhinoReason.Unsupported, (hsv, modifier))))
                .As()
                .Map(stops => (WidgetPaint)(painted with { Stops = stops })),
            shifted: static (modifier, painted) => new Shifted(painted.By.Add(modifier)));
}

public sealed record GradientStop(Scalar Position, Either<ColorBinding, WidgetPaint.Hsv> Color) {
    public Option<StateEdit> Removed { get; init; }
}

public sealed record Gradient(Place From, Place To, GradientType Type, Seq<GradientStop> Stops) {
    public Scalar Repeat { get; init; } = 1d;
}

public sealed record WidgetShadow(Vector2d Offset, double Blur, double Alpha);

public sealed record WidgetTransition(NodaTime.Duration Over) {
    public Option<(double X1, double Y1, double X2, double Y2)> Curve { get; init; }
}

public sealed record WidgetStyle : Monoid<WidgetStyle> {

    // --- [PAINTS]

    public Option<WidgetPaint> Stroke { get; init; }
    public Option<WidgetPaint> Fill { get; init; }
    public Option<WidgetPaint> Ink { get; init; }
    public Option<WidgetPaint> Halo { get; init; }
    public Option<WidgetPaint> Preview { get; init; }
    public Option<WidgetShadow> Shadow { get; init; }
    public Option<Scalar> Opacity { get; init; }
    public Option<double> OccludedOpacity { get; init; }
    public Option<double> InactiveOpacity { get; init; }
    public Option<double> InactiveWidth { get; init; }
    public Option<double> GhostedOpacity { get; init; }
    public Option<Interval> Fade { get; init; }

    // --- [SIZES]

    public Option<Scalar> Width { get; init; }
    public Option<double> WidthFactor { get; init; }
    public Option<double> HaloWidth { get; init; }
    public Option<(double On, double Off)> Dash { get; init; }
    public Option<Scalar> Extent { get; init; }
    public Option<Scalar> Inner { get; init; }
    public Option<Scalar> Corner { get; init; }
    public Option<double> PickboxRadius { get; init; }
    public Option<Vector2d> Inset { get; init; }
    public Option<double> Gap { get; init; }
    public Option<PointStyle> Point { get; init; }

    // --- [TEXT]

    public Option<string> Face { get; init; }
    public Option<Scalar> FontSize { get; init; }
    public Option<Font.FontWeight> Weight { get; init; }
    public Option<Font.FontStyle> Slant { get; init; }
    public Option<Font.FontStretch> Stretch { get; init; }
    public Option<double> Tracking { get; init; }
    public Option<bool> Uppercase { get; init; }

    // --- [STATES]

    public Option<WidgetTransition> Transition { get; init; }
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
                Shadow = other.Shadow | Shadow,
                Opacity = other.Opacity | Opacity,
                OccludedOpacity = other.OccludedOpacity | OccludedOpacity,
                InactiveOpacity = other.InactiveOpacity | InactiveOpacity,
                InactiveWidth = other.InactiveWidth | InactiveWidth,
                GhostedOpacity = other.GhostedOpacity | GhostedOpacity,
                Fade = other.Fade | Fade,
                Width = other.Width | Width,
                WidthFactor = other.WidthFactor | WidthFactor,
                HaloWidth = other.HaloWidth | HaloWidth,
                Dash = other.Dash | Dash,
                Extent = other.Extent | Extent,
                Inner = other.Inner | Inner,
                Corner = other.Corner | Corner,
                PickboxRadius = other.PickboxRadius | PickboxRadius,
                Inset = other.Inset | Inset,
                Gap = other.Gap | Gap,
                Point = other.Point | Point,
                Face = other.Face | Face,
                FontSize = other.FontSize | FontSize,
                Weight = other.Weight | Weight,
                Slant = other.Slant | Slant,
                Stretch = other.Stretch | Stretch,
                Tracking = other.Tracking | Tracking,
                Uppercase = other.Uppercase | Uppercase,
                Transition = other.Transition | Transition,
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
    internal static ColorBinding Ink { get; } = Text(Legible(4.5d));
    internal static ColorBinding PanelInk { get; } = Text(new ColorModifier.Legible(PanelBackground, 4.5d));
    internal static ColorBinding Accent { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectedObjectColor));
    internal static ColorBinding Feedback { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.FeedbackColor), Legible(3d));
    internal static ColorBinding Focus { get; } = Accent.With(Legible(3d));
    internal static ColorBinding Tracking { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.TrackingColor));
    internal static ColorBinding Captured { get; } = Setting(typeof(SmartTrackSettings), nameof(SmartTrackSettings.ActivePointColor));
    internal static ColorBinding Falloff { get; } = Setting(typeof(SoftTransformSettings), nameof(SoftTransformSettings.FalloffColor));
    internal static ColorBinding Modified { get; } = new ColorBinding.Inherit(new ThemeKey.Paint(PaintColor.ModifiedValueControlColor), [Legible(3d)]);

    internal static ColorBinding.Inherit Setting(Type owner, string member, params Seq<ColorModifier> modifiers) => new(new ThemeKey.Setting(owner, member), modifiers);

    private static ColorBinding.Inherit Text(ColorModifier legible)
        => new(new ThemeKey.Entry(Zone.Content, RhinoTheme.Combine(owner: null, nameof(ThemeZone.Text), nameof(TextThemeElement.Enabled))), [legible]);

    private static ColorModifier.Legible Legible(double ratio) => new(new ThemeKey.Ground(), ratio);

    private static ColorModifier.Adjust Alpha(double alpha) => new(ColorChannel.Alpha, alpha);

    // --- [STATES]

    internal static WidgetTransition ValueTransition { get; } = Over(150d);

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
        InactiveOpacity = 0.32d,
        InactiveWidth = 0.75d,
        GhostedOpacity = 0.40d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.5d, Transition = Over(120d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { WidthFactor = 1.5d, Stroke = Some<WidgetPaint>(Feedback), Transition = Over(80d) }),
            (WidgetStyleState.Selected, new WidgetStyle {
                Stroke = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, Accent, Ink)),
                Halo = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, GroundHalo, Accent)),
                HaloWidth = 2d,
                Transition = Over(120d),
            }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Halo = Some<WidgetPaint>(Ground), Transition = Over(100d) })),
    });

    internal static WidgetStyle PanelStates { get; } = s_states.Combine(new WidgetStyle {
        Ink = Some<WidgetPaint>(Ink),
        Extent = Some<Scalar>(22d),
        FontSize = Some<Scalar>(12d),
        InactiveOpacity = 0.32d,
        GhostedOpacity = 0.40d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Fill = Toward(Ink, 0.06d), Stroke = Toward(Ink, 0.06d), Transition = Over(120d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Fill = Toward(Ink, 0.12d), Stroke = Toward(Ink, 0.12d), Transition = Over(80d) }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Transition = Over(100d) })),
    });

    internal static WidgetStyle FloatingStates { get; } = s_states.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(PanelGround.With(Alpha(0.92d))),
        Stroke = Some<WidgetPaint>(PanelInk.With(Alpha(0.14d))),
        Ink = Some<WidgetPaint>(PanelInk),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(6d),
        Inset = new Vector2d(6d, 3d),
        Gap = 12d,
        FontSize = Some<Scalar>(12d),
    });

    private static WidgetTransition Over(double milliseconds) => new(NodaTime.Duration.FromMilliseconds(milliseconds));

    internal static Option<WidgetPaint> Toward(ColorBinding target, double amount) => Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(target, amount)));

    // --- [SHEETS]

    public static WidgetStyleSheet Empty { get; } = new(HashMap<(WidgetRole, Option<uint>), WidgetStyle>());

    internal static WidgetStyleSheet Base => s_base((GumballSettings.TipLength, GumballSettings.TipWidth));

    private static readonly Func<(double Length, double Width), WidgetStyleSheet> s_base = memoUnsafe<(double Length, double Width), WidgetStyleSheet>(static tip =>
        new(toHashMap(
            toSeq(WidgetRole.Items).Map(role => Row(role, role == WidgetRole.Axis ? role.Style with { Extent = Some<Scalar>(tip.Length), Inner = Some<Scalar>(tip.Width) } : role.Style))
            + toSeq(Enum.GetValues<WidgetColor>()).Map(static (member, index) => Row(WidgetRole.Handle, Stroked(new ColorBinding.Inherit(new ThemeKey.Widget(member), [Legible(3d)])), (uint)index))
            + Seq(nameof(GumballSettings.XAxisColor), nameof(GumballSettings.YAxisColor), nameof(GumballSettings.ZAxisColor))
                .Map(static (member, index) => Row(WidgetRole.Axis, Stroked(Setting(typeof(GumballSettings), member, Legible(3d))), (uint)index))
            + Seq(Row(WidgetRole.Marquee, Stroked(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingStrokeColor))) with {
                Fill = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingFillColor))),
            }, 1u)))));

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConcurrentDictionary<(WidgetRole Role, Option<uint> Series), WidgetStyle>> s_rows = [];

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConditionalWeakTable<WidgetStyleSheet, WidgetStyleSheet>> s_combined = [];

    internal WidgetStyle this[WidgetRole role, Option<uint> series]
        => s_rows.GetOrAdd(this, static _ => []).GetOrAdd((role, series), static (key, sheet) => sheet.Styled(key.Role, key.Series), this);

    private WidgetStyle Styled(WidgetRole role, Option<uint> series) {
        WidgetStyle own = Styles.Find((role, Option<uint>.None)).IfNone(WidgetStyle.Empty)
            .Combine(series.Bind(held => Styles.Find((role, Some(held)))).IfNone(WidgetStyle.Empty));
        return own with { Preview = own.Preview | Styles.Find((WidgetRole.Preview, Option<uint>.None)).Bind(static preview => preview.Stroke) };
    }

    public WidgetStyleSheet Combine(WidgetStyleSheet other)
        => (Styles.IsEmpty, other.Styles.IsEmpty) switch {
            (_, true) => this,
            (true, _) => other,
            _ => s_combined.GetOrAdd(this, static _ => []).GetOrAdd(other, over => new(Styles.Union(over.Styles, Merge: static (_, under, held) => under.Combine(held)))),
        };

    public WidgetStyleSheet Tinted(ColorBinding paint)
        => Combine(new WidgetStyleSheet(toHashMap(
            Seq(WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview).Map(role => Row(role, Stroked(paint.With(Legible(3d)))))
            + Seq(Row(WidgetRole.TickLabel, new WidgetStyle { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, WidgetStyle style, Option<uint> series = default) => ((role, series), style);

    private static WidgetStyle Stroked(ColorBinding paint) => new() { Stroke = Some<WidgetPaint>(paint) };

    internal static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));
}
