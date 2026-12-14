using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Theme;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WidgetRole {
    public static readonly WidgetRole Handle = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize * 5d), Fill = Some<WidgetPaint>(WidgetStyleSheet.Ground), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 0.30d,
        States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Some<WidgetPaint>(WidgetStyleSheet.Feedback) })),
    }));
    public static readonly WidgetRole Axis = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d), Extent = Some<Scalar>(GumballSettings.TipLength), Inner = Some<Scalar>(GumballSettings.TipWidth), OccludedOpacity = 1d,
    }));
    public static readonly WidgetRole Line = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.5d), OccludedOpacity = 0.30d }));
    public static readonly WidgetRole Trace = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1d), OccludedOpacity = 0.30d }));
    public static readonly WidgetRole Guide = new(static () =>
        WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1d), Dash = (4d, 4d), OccludedOpacity = 0.30d }));
    public static readonly WidgetRole Sweep = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.16d), OccludedOpacity = 0.30d, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Feedback), Width = Some<Scalar>(1d) }));
    public static readonly WidgetRole Tick = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.25d), Halo = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.75d), OccludedOpacity = 0.30d,
    }));
    public static readonly WidgetRole TickLabel = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Ink = Some<WidgetPaint>(WidgetStyleSheet.Ink), FontSize = Some<Scalar>(11d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.86d), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.12d), Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(3d), Inset = new Vector2d(4d, 1d), Gap = 4d, OccludedOpacity = 0.30d,
    }));
    public static readonly WidgetRole Readout = new(static () => WidgetStyleSheet.s_floatingStates);
    public static readonly WidgetRole Snap = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Tracking), Width = Some<Scalar>(1d), Dash = (3d, 3d), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d), Opacity = Some<Scalar>(0.45d),
        States = HashMap((WidgetStyleState.Selected, new WidgetStyle {
            Fill = Some<WidgetPaint>(WidgetStyleSheet.Captured), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Captured), Halo = Some<WidgetPaint>(WidgetStyleSheet.GroundHalo), Extent = Some<Scalar>(6d), Opacity = Some<Scalar>(1d),
        })),
    }));
    public static readonly WidgetRole Modified = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize), Fill = Some<WidgetPaint>(WidgetStyleSheet.Modified), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Modified), Width = Some<Scalar>(1d),
        OccludedOpacity = 0.30d,
    }));
    public static readonly WidgetRole Marquee = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowStrokeColor))),
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowFillColor))),
        Width = Some<Scalar>(1d), OccludedOpacity = 1d,
    }));
    public static readonly WidgetRole Candidate = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.EditCandidateColor))),
    }));
    public static readonly WidgetRole Falloff = new(static () => WidgetStyleSheet.s_viewportStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Falloff), OccludedOpacity = 0.30d,
    }));
    public static readonly WidgetRole Tooltip = new(static () => WidgetStyleSheet.s_floatingStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.BackgroundColor))),
        Ink = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.TextColor))),
    }));
    public static readonly WidgetRole Panel = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.92d), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(10d), Inset = new Vector2d(12d, 12d), Gap = 6d,
    }));
    public static readonly WidgetRole Title = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle { FontSize = Some<Scalar>(13d), Weight = Font.FontWeight.Semibold }));
    public static readonly WidgetRole Section = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle { FontSize = Some<Scalar>(11d), Ink = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Caption = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle { Ink = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Field = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Ground.With(new ColorModifier.Mix(WidgetStyleSheet.Ink, 0.06d))), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(4d),
    }));
    public static readonly WidgetRole Track = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d) }));
    public static readonly WidgetRole Indicator = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.26d),
        States = HashMap(
            (WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.38d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.38d) })),
    }));
    public static readonly WidgetRole Span = new(static () => Indicator.Style().Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(2d) }));
    public static readonly WidgetRole Segment = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.21d), Corner = Some<Scalar>(3d), States = HashMap((WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.29d) })),
    }));
    public static readonly WidgetRole Button = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.21d), Corner = Some<Scalar>(4d) }));
    public static readonly WidgetRole Primary = new(static () => WidgetStyleSheet.s_panelStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Ink), Ink = Some<WidgetPaint>(WidgetStyleSheet.Ground), Corner = Some<Scalar>(4d),
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Toward(WidgetStyleSheet.Ground, 0.10d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Fill = WidgetStyleSheet.Toward(WidgetStyleSheet.Ground, 0.18d) })),
    }));

    [UseDelegateFromConstructor]
    internal partial WidgetStyle Style();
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

    internal static readonly WidgetStyle s_viewportStates = s_states.Combine(new WidgetStyle {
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

    internal static readonly WidgetStyle s_panelStates = s_states.Combine(new WidgetStyle {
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

    internal static readonly WidgetStyle s_floatingStates = s_states.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(PanelGround.With(Alpha(0.92d))),
        Stroke = Some<WidgetPaint>(PanelInk.With(Alpha(0.14d))),
        Ink = Some<WidgetPaint>(PanelInk),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(6d),
        Inset = new Vector2d(6d, 3d),
        Gap = 12d,
        FontSize = Some<Scalar>(12d),
    });

    private static readonly Seq<WidgetRole> s_stroked = [WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview];

    private static WidgetTransition Over(double milliseconds) => new(NodaTime.Duration.FromMilliseconds(milliseconds));

    internal static Option<WidgetPaint> Toward(ColorBinding target, double amount) => Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(target, amount)));

    // --- [SHEETS]

    public static WidgetStyleSheet Empty { get; } = new(HashMap<(WidgetRole, Option<uint>), WidgetStyle>());

    internal static WidgetStyleSheet Base => s_base((GumballSettings.TipLength, GumballSettings.TipWidth));

    private static readonly Func<(double Length, double Width), WidgetStyleSheet> s_base = memoUnsafe<(double Length, double Width), WidgetStyleSheet>(static _ =>
        new(toHashMap(
            toSeq(WidgetRole.Items).Map(static role => Row(role, role.Style()))
            + Seq(Row(WidgetRole.Marquee, 1u, new WidgetStyle {
                Stroke = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingStrokeColor))),
                Fill = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingFillColor))),
            }))
            + toSeq(Enum.GetValues<WidgetColor>()).Map(static (member, index) =>
                Row(WidgetRole.Handle, (uint)index, new WidgetStyle { Stroke = Some<WidgetPaint>(new ColorBinding.Inherit(new ThemeKey.Widget(member), [Legible(3d)])) }))
            + Seq(nameof(GumballSettings.XAxisColor), nameof(GumballSettings.YAxisColor), nameof(GumballSettings.ZAxisColor)).Map(static (member, index) =>
                Row(WidgetRole.Axis, (uint)index, new WidgetStyle { Stroke = Some<WidgetPaint>(Setting(typeof(GumballSettings), member, Legible(3d))) })))));

    internal WidgetStyle this[WidgetRole role, Option<uint> series] {
        get {
            WidgetStyle own = Styles.Find((role, Option<uint>.None)).IfNone(WidgetStyle.Empty)
                .Combine(series.Bind(held => Styles.Find((role, Some(held)))).IfNone(WidgetStyle.Empty));
            return own with { Preview = own.Preview | Styles.Find((WidgetRole.Preview, Option<uint>.None)).Bind(static preview => preview.Stroke) };
        }
    }

    public WidgetStyleSheet Combine(WidgetStyleSheet other)
        => (Styles.IsEmpty, other.Styles.IsEmpty) switch {
            (_, true) => this,
            (true, _) => other,
            _ => new(Styles.Union(other.Styles, Merge: static (_, under, over) => under.Combine(over))),
        };

    public WidgetStyleSheet Tinted(ColorBinding paint)
        => Combine(new WidgetStyleSheet(toHashMap(
            s_stroked.Map(role => Row(role, Option<uint>.None, new WidgetStyle { Stroke = Some<WidgetPaint>(paint.With(Legible(3d))) }))
            + Seq(Row(WidgetRole.TickLabel, Option<uint>.None, new WidgetStyle { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, Option<uint> series, WidgetStyle style) => ((role, series), style);

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, WidgetStyle style) => Row(role, Option<uint>.None, style);

    internal static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));
}

internal sealed record StyleEnvironment(HashMap<ThemeKey, Unicolour> Palette, Unicolour View, Unicolour Panel, AccessibilityDisplay Accessibility, double PickboxRadius, string Face) {
    private readonly Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> _colors = [];

    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> Earlier { get; init; } = [];

    public HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle> Shadows { get; private init; }

    public bool Dark => ColorModifier.IsDark(View);

    public StyleEnvironment Next(HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle> shadows)
        => new(Palette, View, Panel, Accessibility, PickboxRadius, Face) { Earlier = _colors, Shadows = shadows };

    public Fin<rasm_rhino_color> Color(ColorBinding binding, Unicolour on, double floor, bool opaque) {
        (ColorBinding Binding, Unicolour On, double Floor, bool Opaque) key = (binding, on, floor, opaque);
        return _colors.TryGetValue(key, out Fin<rasm_rhino_color>? held) ? held
            : _colors[key] = Earlier.TryGetValue(key, out Fin<rasm_rhino_color>? earlier) ? earlier : Resolved();

        Fin<rasm_rhino_color> Resolved()
            => RhinoTheme.Resolved(binding, Palette, on, floor)
                .Map(color => opaque ? on.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color)
                .Map(static color => new rasm_rhino_color { argb = unchecked((uint)RhinoTheme.ToColor(color).ToArgb()) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class Styles {

    // --- [ENVIRONMENTS]

    private static readonly Atom<HashMap<((double Blur, double Alpha, double Corner) Shape, double Scale), rasm_rhino_handle>> s_shadows = Atom(HashMap<((double, double, double), double), rasm_rhino_handle>());

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    internal static IO<(StyleEnvironment First, StyleEnvironment Alternate)> Environments(Atom<Option<StyleEnvironment>> latest, Seq<WidgetStyle> styles)
        => from held in latest.Value.Match(Some: static environment => IO.pure(environment), None: static () => Current)
           from shadows in Shadows(held.Accessibility.ReduceTransparency ? [] : styles)
           let first = held.Next(shadows)
           from kept in writeIO(latest, Some(first))
           from alternate in IO.lift(() => first with { View = s_grounds(!first.Dark) })
           select (first, alternate);

    private static IO<StyleEnvironment> Current
        => from palette in RhinoTheme.HostPalette
           from accessibility in IHostPlatform.Current.Accessibility
           from environment in IO.lift(() => (Ground(palette, RhinoTheme.ViewportBackground), Ground(palette, WidgetStyleSheet.PanelBackground))
               .Apply((view, panel) => new StyleEnvironment(palette, view, panel, accessibility, ModelAidSettings.MousePickboxRadius, AppearanceSettings.DefaultFontFaceName))
               .As())
           select environment;

    private static Fin<Unicolour> Ground(HashMap<ThemeKey, Unicolour> palette, ThemeKey key) => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key));

    private static IO<HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle>> Shadows(Seq<WidgetStyle> styles)
        => toSeq(styles.AsEnumerable().Select(static style => style.Shadow.Map(cast => (cast.Blur, cast.Alpha, Corner: CornerOf(style)))).Somes().Distinct().ToArray()) switch {
            { IsEmpty: true } => IO.pure(HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle>()),
            var cast => from scale in IO.lift(static () => (double)NSScreen.Screens.Max(static screen => screen.BackingScaleFactor))
                        from held in cast.Traverse(key => Shadowed(key, scale)).As()
                        select toHashMap(held),
        };

    private static IO<((double Blur, double Alpha, double Corner) Key, rasm_rhino_handle Image)> Shadowed((double Blur, double Alpha, double Corner) key, double scale)
        => s_shadows.Value.Find((key, scale)).Match(
            Some: image => IO.pure((key, image)),
            None: () => (from shape in Blurred(key.Blur, key.Alpha, key.Corner, scale)
                         from image in shape.Acquire()
                         from held in IO.lift(() => s_shadows.Swap(known => known.AddOrUpdate((key, scale), image)))
                         from forgotten in Products.Released(IO.lift(() => ignore(s_shadows.Swap(known => known.Remove((key, scale))))))
                         select (key, image)).Scoped());

    private static IO<DisplayImage> Blurred(double blur, double alpha, double corner, double scale)
        => IO.lift(() => {
            int slice = (int)double.Ceiling((blur + corner) * scale);
            int side = (2 * slice) + 1;
            NFloat round = (NFloat)(corner * scale);
            double edge = slice - round;
            double reach = side + (6d * blur * scale);
            double away = (2d * side) + reach;
            byte[] pixels = new byte[side * side * 4];
            using CGColorSpace? space = CGColorSpace.CreateSrgb();
            using CGBitmapContext context = new(pixels, side, side, 8, side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
            using NSColor shadow = NSColor.Shadow.ColorWithAlphaComponent((NFloat)alpha);
            Seq((false, false), (true, false), (false, true), (true, true)).Iter(quadrant => {
                (bool right, bool far) = quadrant;
                using CGPath shape = new();
                shape.AddRoundedRect(new CGRect((right ? side - edge - reach : edge) + away, far ? side - edge - reach : edge, reach, reach), round, round);
                context.SaveState();
                context.ClipToRect(new CGRect(right ? slice + 1d : 0d, far ? slice + 1d : 0d, right ? slice : slice + 1d, far ? slice : slice + 1d));
                context.SetShadow(new CGSize(-away, 0d), (NFloat)(blur * scale), shadow.CGColor);
                context.AddPath(shape);
                context.FillPath();
                context.RestoreState();
            });

            return (DisplayImage)new DisplayImage.Pixels(pixels, new(side, side));
        });

    private static readonly (double X1, double Y1, double X2, double Y2) s_ease = Eased();

    private static (double X1, double Y1, double X2, double Y2) Eased() {
        using CAMediaTimingFunction curve = CAMediaTimingFunction.FromName(CAMediaTimingFunction.EaseOut);
        (CGPoint first, CGPoint second) = (curve.GetControlPoint(1), curve.GetControlPoint(2));
        return (first.X, first.Y, second.X, second.Y);
    }

    internal static rasm_rhino_transition Transition(WidgetTransition transition, StyleEnvironment environment) {
        (double x1, double y1, double x2, double y2) = transition.Curve.IfNone(s_ease);
        return new() { seconds = environment.Accessibility.ReduceMotion ? 0d : transition.Over.TotalSeconds, x1 = x1, y1 = y1, x2 = x2, y2 = y2 };
    }

    private static double CornerOf(WidgetStyle style) => style.Corner.Bind(static corner => corner is Scalar.Constant(var value) ? Some(value) : None).IfNone(0d);

    // --- [ROWS]

    private static readonly ImmutableArray<(rasm_rhino_style_state State, Option<WidgetStyleState> Of)> s_entered =
        [.. Enum.GetValues<rasm_rhino_style_state>().Select(static state => (state, toSeq(WidgetStyleState.Items).Find(held => held.Lowered == state)))];

    extension(DisplayList list) {
        internal rasm_rhino_style Style(WidgetStyle style, StyleEnvironment environment, Unicolour on) {
            WidgetStyle idle = style with { States = [] };
            rasm_rhino_state_style resting = list.Surface(idle, idle, marked: false, environment, on);
            rasm_rhino_style lowered = new() {
                preview = list.Paint(style.Preview, idle: None, environment, on, Floor(environment, 4.5d), opaque: false),
                shadow = style.Shadow.Bind(cast => environment.Shadows.Find((cast.Blur, cast.Alpha, CornerOf(style))).Map(image =>
                    new rasm_rhino_shadow { image = image, offset = cast.Offset, blur = cast.Blur })).IfNone(default(rasm_rhino_shadow)),
                font = list.Fonts.Interned(new rasm_rhino_font {
                    family = list.Lowered(style.Face.IfNone(environment.Face)),
                    weight = style.Weight.IfNone(Font.FontWeight.Normal),
                    style = style.Slant.IfNone(Font.FontStyle.Upright),
                    stretch = style.Stretch.IfNone(Font.FontStretch.Medium),
                }),
                inset = style.Inset.IfNone(Vector2d.Zero),
                fade = style.Fade.IfNone(default(Interval)),
                gap = style.Gap.IfNone(0d),
                pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
                occluded_opacity = style.OccludedOpacity.IfNone(0d),
                inactive_opacity = style.InactiveOpacity.IfNone(1d),
                inactive_width = style.InactiveWidth.IfNone(1d),
                ghosted_opacity = style.GhostedOpacity.IfNone(0d),
                tracking = style.Tracking.IfNone(0d),
                point_style = style.Point.IfNone(PointStyle.Simple),
                flags = style.Uppercase.IfNone(noneValue: false) ? rasm_rhino_style_flags.uppercase : default,
            };
            ImmutableArray.CreateRange(s_entered, row => (
                Own: row.Of.Bind(style.States.Find),
                Marked: environment.Accessibility.DifferentiateWithoutColor && row.State is rasm_rhino_style_state.hover or rasm_rhino_style_state.pressed or rasm_rhino_style_state.selected) switch {
                    ( { IsNone: true }, false) => resting,
                    var (own, marked) => list.Surface(idle, own.Map(idle.Combine).IfNone(idle), marked, environment, on),
                }).AsSpan().CopyTo(lowered.states);
            return lowered;
        }

        internal rasm_rhino_gradient Fill(Gradient gradient, StyleEnvironment environment, Unicolour on)
            => new() {
                from = list.Lowered(gradient.From),
                to = list.Lowered(gradient.To),
                repeat = list.Lowered(gradient.Repeat),
                stops = list.StopRows(gradient.Stops, environment, on, Floor(environment, 4.5d), opaque: false),
                type = gradient.Type,
            };

        private rasm_rhino_state_style Surface(WidgetStyle idle, WidgetStyle state, bool marked, StyleEnvironment environment, Unicolour on) {
            bool solid = environment.Accessibility.ReduceTransparency || environment.Accessibility.IncreaseContrast;
            return new() {
                fill = list.Paint(state.Fill, idle.Fill, environment, on, Floor(environment, 4.5d), solid && state.Ink.IsSome),
                stroke = list.Paint(state.Stroke, idle.Stroke, environment, on, Floor(environment, 4.5d), opaque: false),
                ink = list.Paint(state.Ink, idle.Ink, environment, on, Floor(environment, 7d), opaque: false),
                halo = list.Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetStyleSheet.GroundHalo) : state.Halo, idle.Halo, environment, on, Floor(environment, 4.5d), opaque: false),
                width = list.Lowered((state.Width.IfNone(0d) * Math.Max(state.WidthFactor.IfNone(1d), marked ? 1.5d : 0d)) + Floor(environment, 0.5d)),
                opacity = list.Lowered(state.Opacity.Map(stated => solid && stated is Scalar.Constant(> 0d and < 1d) ? 1d : stated).IfNone(1d)),
                extent = list.Lowered(state.Extent.IfNone(0d)),
                inner = list.Lowered(state.Inner.IfNone(0d)),
                corner = list.Lowered(state.Corner.IfNone(0d)),
                font_size = list.Lowered(state.FontSize.IfNone(0d)),
                transition = state.Transition.Map(timing => Transition(timing, environment)).IfNone(default(rasm_rhino_transition)),
                halo_width = state.HaloWidth.IfNone(marked ? 1d : 0d) + Floor(environment, 0.5d),
                dash_on = state.Dash.Map(static dash => dash.On).IfNone(0d),
                dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0d),
            };
        }

        private rasm_rhino_paint Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, Unicolour on, double floor, bool opaque)
            => paint.Map(held => held.Switch(
                (List: list, Idle: idle, StyleEnvironment: environment, On: on, Floor: floor, Opaque: opaque),
                @fixed: static (state, painted) => new rasm_rhino_paint { color = state.List.Settled(state.StyleEnvironment.Color(painted.Color, state.On, state.Floor, state.Opaque)) },
                hsv: static (state, painted) => new rasm_rhino_paint { color_components = state.List.Hued(painted) },
                ramp: static (state, painted) => new rasm_rhino_paint {
                    at = state.List.Lowered(painted.At),
                    stops = state.List.StopRows(painted.Stops, state.StyleEnvironment, state.On, state.Floor, state.Opaque),
                },
                shifted: static (state, painted) => state.List.Paint(
                    state.List.Settled(state.Idle.Traverse(prior => painted.By.FoldM(prior, static (paint, modifier) => paint.Modified(modifier)).As()).As()),
                    idle: None,
                    state.StyleEnvironment,
                    state.On,
                    state.Floor,
                    state.Opaque))).IfNone(default(rasm_rhino_paint));

        private rasm_rhino_range StopRows(Seq<GradientStop> stops, StyleEnvironment environment, Unicolour on, double floor, bool opaque)
            => list.Stops.Add(stops, stop => stop.Color.Match(
                Left: binding => new rasm_rhino_stop { position = list.Lowered(stop.Position), color = list.Settled(environment.Color(binding, on, floor, opaque)) },
                Right: hsv => new rasm_rhino_stop { position = list.Lowered(stop.Position), color_components = list.Hued(hsv) }));

        private rasm_rhino_range Hued(WidgetPaint.Hsv paint) => list.Scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), list.Lowered);
    }

    private static double Floor(StyleEnvironment environment, double raised) => environment.Accessibility.IncreaseContrast ? raised : 0d;
}
