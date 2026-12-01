using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Rasm.Rhino.Display;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.UI;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Theme;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WidgetRole {
    public static readonly WidgetRole Handle = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize * 5d), Fill = Some<WidgetPaint>(WidgetStyleSheet.Ground), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 0.30f,
        States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Some<WidgetPaint>(WidgetStyleSheet.Pressing) })),
    }));
    public static readonly WidgetRole Axis = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d), Extent = Some<Scalar>(GumballSettings.TipLength), Inner = Some<Scalar>(GumballSettings.TipWidth), OccludedOpacity = 1f,
    }));
    public static readonly WidgetRole Line = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.5d), OccludedOpacity = 0.30f }));
    public static readonly WidgetRole Trace = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1d), OccludedOpacity = 0.30f }));
    public static readonly WidgetRole Guide = new(static () =>
        WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1d), Dash = (4f, 4f), OccludedOpacity = 0.30f }));
    public static readonly WidgetRole Sweep = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.16d), OccludedOpacity = 0.30f, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Feedback), Width = Some<Scalar>(1d) }));
    public static readonly WidgetRole Tick = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.25d), Halo = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.75d), OccludedOpacity = 0.30f,
    }));
    public static readonly WidgetRole TickLabel = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Ink = Some<WidgetPaint>(WidgetStyleSheet.Ink), FontSize = Some<Scalar>(11d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.86d), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.12d), Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(3d), Inset = (4f, 2f), OccludedOpacity = 0.30f,
    }));
    public static readonly WidgetRole Readout = new(static () => WidgetStyleSheet.FloatingStates);
    public static readonly WidgetRole Snap = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Tracking), Width = Some<Scalar>(1d), Dash = (3f, 3f), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d), Opacity = Some<Scalar>(0.45d),
        States = HashMap((WidgetStyleState.Selected, new WidgetStyle {
            Fill = Some<WidgetPaint>(WidgetStyleSheet.Captured), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Captured), Halo = Some<WidgetPaint>(WidgetStyleSheet.GroundHalo), Extent = Some<Scalar>(6d), Opacity = Some<Scalar>(1d),
        })),
    }));
    public static readonly WidgetRole Modified = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize), Fill = Some<WidgetPaint>(WidgetStyleSheet.Modified), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Modified), Width = Some<Scalar>(1d),
        OccludedOpacity = 0.30f,
    }));
    public static readonly WidgetRole Marquee = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowStrokeColor))),
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowFillColor))),
        Width = Some<Scalar>(1d), OccludedOpacity = 1f,
    }));
    public static readonly WidgetRole Candidate = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.EditCandidateColor))),
    }));
    public static readonly WidgetRole Falloff = new(static () => WidgetStyleSheet.ViewportStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(SoftTransformSettings), nameof(SoftTransformSettings.FalloffColor))), OccludedOpacity = 0.30f,
    }));
    public static readonly WidgetRole Tooltip = new(static () => WidgetStyleSheet.FloatingStates.Combine(new WidgetStyle {
        Fill = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.BackgroundColor))),
        Ink = Some<WidgetPaint>(WidgetStyleSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.TextColor))),
    }));
    public static readonly WidgetRole Panel = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.92d), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(10d), Inset = (12f, 12f), Gap = 6f,
    }));
    public static readonly WidgetRole Title = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle { FontSize = Some<Scalar>(13d), Weight = Font.FontWeight.Semibold }));
    public static readonly WidgetRole Section = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle { FontSize = Some<Scalar>(11d), Ink = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Caption = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle { Ink = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Field = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.06d), Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(4d),
    }));
    public static readonly WidgetRole Track = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.14d) }));
    public static readonly WidgetRole Span = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.26d), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(2d),
        States = HashMap(
            (WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.38d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.38d) })),
    }));
    public static readonly WidgetRole Segment = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle {
        Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.21d), Corner = Some<Scalar>(3d), States = HashMap((WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.29d) })),
    }));
    public static readonly WidgetRole Button = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.21d), Corner = Some<Scalar>(4d) }));
    public static readonly WidgetRole Primary = new(static () => WidgetStyleSheet.PanelStates.Combine(new WidgetStyle {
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
    public static readonly WidgetStyleState Hover = new(RasmRhinoStyleState.Hover);
    public static readonly WidgetStyleState Pressed = new(RasmRhinoStyleState.Pressed);
    public static readonly WidgetStyleState Selected = new(RasmRhinoStyleState.Selected);
    public static readonly WidgetStyleState Focused = new(RasmRhinoStyleState.Focused);
    public static readonly WidgetStyleState Disabled = new(RasmRhinoStyleState.Disabled);
    public static readonly WidgetStyleState Faulted = new(RasmRhinoStyleState.Faulted);

    internal RasmRhinoStyleState Lowered { get; }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetPaint {

    // --- [CASES]

    public sealed record Fixed(ColorBinding Color) : WidgetPaint;

    public sealed record Hsv(Scalar Hue, Scalar Saturation, Scalar Value, Scalar Alpha) : WidgetPaint;

    public sealed record Ramp(Scalar At, Seq<GradientStop> Stops) : WidgetPaint;

    public sealed record Shifted(params Seq<ColorModifier> By) : WidgetPaint;

    // --- [CONVERSIONS]

    public static implicit operator WidgetPaint(ColorBinding color) => new Fixed(color);

    public static implicit operator WidgetPaint(Unicolour color) => new Fixed(new ColorBinding.Set(color));

    public static WidgetPaint Of(Parameter<Unicolour> color) => new Hsv(color[0], color[1], color[2], color[3]);
}

public sealed record GradientStop {
    public GradientStop(Scalar position, ColorBinding color) => (Position, Color) = (position, color);

    public GradientStop(Scalar position, WidgetPaint.Hsv color) => (Position, Color) = (position, color);

    public Scalar Position { get; }

    public Either<ColorBinding, WidgetPaint.Hsv> Color { get; }

    public Option<StateEdit> Removed { get; init; }
}

public sealed record Gradient(Place From, Place To, GradientType Type, Seq<GradientStop> Stops) {
    public Scalar Repeat { get; init; } = 1d;
}

public sealed record WidgetShadow(float X, float Y, float Blur, float Alpha);

public sealed record WidgetTransition(Duration Over) {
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
    public Option<float> OccludedOpacity { get; init; }
    public Option<float> InactiveOpacity { get; init; }
    public Option<float> InactiveWidth { get; init; }
    public Option<float> GhostedOpacity { get; init; }
    public Option<(float Low, float High)> Fade { get; init; }

    // --- [SIZES]

    public Option<Scalar> Width { get; init; }
    public Option<double> WidthFactor { get; init; }
    public Option<float> HaloWidth { get; init; }
    public Option<(float On, float Off)> Dash { get; init; }
    public Option<Scalar> Extent { get; init; }
    public Option<Scalar> Inner { get; init; }
    public Option<Scalar> Scale { get; init; }
    public Option<Scalar> Corner { get; init; }
    public Option<float> PickboxRadius { get; init; }
    public Option<(float X, float Y)> Inset { get; init; }
    public Option<float> Gap { get; init; }
    public Option<PointStyle> Point { get; init; }

    // --- [TEXT]

    public Option<string> Face { get; init; }
    public Option<Scalar> FontSize { get; init; }
    public Option<Font.FontWeight> Weight { get; init; }
    public Option<Font.FontStyle> Slant { get; init; }
    public Option<Font.FontStretch> Stretch { get; init; }
    public Option<float> Tracking { get; init; }
    public Option<bool> Uppercase { get; init; }

    // --- [STATES]

    public Option<WidgetTransition> Transition { get; init; }
    public HashMap<WidgetStyleState, WidgetStyle> States { get; init; }

    // --- [COMPOSITION]

    public static WidgetStyle Empty { get; } = new();

    public WidgetStyle Combine(WidgetStyle other) =>
        new() {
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
            Scale = other.Scale | Scale,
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
        };
}

public sealed record WidgetStyleSheet(HashMap<(WidgetRole Role, Option<uint> Series), WidgetStyle> Styles) : Monoid<WidgetStyleSheet> {

    // --- [PAINTS]

    internal static ThemeKey ViewportBackground { get; } = new ThemeKey.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.ViewportBackgroundColor));
    internal static ThemeKey PanelBackground { get; } = new ThemeKey.Entry(Zone.Content, nameof(ThemeZone.Background));
    internal static ColorBinding Ground { get; } = new ColorBinding.Inherit(new ThemeKey.Ground(), []);
    internal static ColorBinding GroundHalo { get; } = Ground.With(Alpha(0.7d));
    internal static ColorBinding PanelGround { get; } = new ColorBinding.Inherit(PanelBackground, []);
    internal static ColorBinding Ink { get; } = Text(Legible(4.5d));
    internal static ColorBinding PanelInk { get; } = Text(new ColorModifier.Legible(PanelBackground, 4.5d));
    internal static ColorBinding Accent { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectedObjectColor));
    internal static ColorBinding Feedback { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.FeedbackColor));
    internal static ColorBinding Pressing { get; } = Feedback.With(Legible(3d));
    internal static ColorBinding Focus { get; } = Accent.With(Legible(3d));
    internal static ColorBinding Tracking { get; } = Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.TrackingColor));
    internal static ColorBinding Captured { get; } = Setting(typeof(SmartTrackSettings), nameof(SmartTrackSettings.ActivePointColor));
    internal static ColorBinding Modified { get; } = new ColorBinding.Inherit(new ThemeKey.Paint(PaintColor.ModifiedValueControlColor), [Legible(3d)]);

    internal static ColorBinding.Inherit Setting(Type owner, string member, params Seq<ColorModifier> modifiers) => new(new ThemeKey.Setting(owner, member), modifiers);

    private static ColorBinding.Inherit Text(ColorModifier legible) =>
        new(new ThemeKey.Entry(Zone.Content, RhinoTheme.Combine(owner: null, nameof(ThemeZone.Text), nameof(TextThemeElement.Enabled))), [legible]);

    private static ColorModifier.Legible Legible(double ratio) => new(new ThemeKey.Ground(), ratio);

    private static ColorModifier.Adjust Alpha(double alpha) => new(ColorChannel.Alpha, alpha);

    // --- [STATES]

    internal static WidgetTransition ValueTransition { get; } = Over(150d);

    private static readonly WidgetStyle DisabledDelta = new() {
        Fill = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Stroke = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Ink = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Halo = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Opacity = Some<Scalar>(0.48d),
    };

    private static readonly WidgetStyle FaultedDelta = new() { Stroke = Some<WidgetPaint>(Pressing), Dash = (3f, 2f), WidthFactor = 1.5d, Transition = Over(80d) };

    internal static readonly WidgetStyle ViewportStates = new() {
        Halo = Some<WidgetPaint>(GroundHalo),
        HaloWidth = 1f,
        InactiveOpacity = 0.32f,
        InactiveWidth = 0.75f,
        GhostedOpacity = 0.40f,
        Transition = ValueTransition,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.5d, Scale = Some<Scalar>(1.15d), Transition = Over(120d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { WidthFactor = 1.5d, Scale = Some<Scalar>(1.15d), Stroke = Some<WidgetPaint>(Pressing), Transition = Over(80d) }),
            (WidgetStyleState.Selected, new WidgetStyle {
                Stroke = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, Accent, Ink)),
                Halo = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, GroundHalo, Accent)),
                HaloWidth = 2f,
                Transition = Over(120d),
            }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Halo = Some<WidgetPaint>(Ground), Transition = Over(100d) }),
            (WidgetStyleState.Disabled, DisabledDelta),
            (WidgetStyleState.Faulted, FaultedDelta)),
    };

    internal static readonly WidgetStyle PanelStates = new() {
        Ink = Some<WidgetPaint>(Ink),
        Extent = Some<Scalar>(22d),
        FontSize = Some<Scalar>(12d),
        InactiveOpacity = 0.32f,
        GhostedOpacity = 0.40f,
        Transition = Over(150d),
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Fill = Toward(Ink, 0.06d), Stroke = Toward(Ink, 0.06d), Transition = Over(120d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Fill = Toward(Ink, 0.12d), Stroke = Toward(Ink, 0.12d), Transition = Over(80d) }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Transition = Over(100d) }),
            (WidgetStyleState.Disabled, DisabledDelta),
            (WidgetStyleState.Faulted, FaultedDelta)),
    };

    internal static readonly WidgetStyle FloatingStates = new() {
        Fill = Some<WidgetPaint>(PanelGround.With(Alpha(0.92d))),
        Stroke = Some<WidgetPaint>(PanelInk.With(Alpha(0.14d))),
        Ink = Some<WidgetPaint>(PanelInk),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(6d),
        Inset = (6f, 6f),
        Gap = 12f,
        FontSize = Some<Scalar>(12d),
        Transition = Over(150d),
        States = HashMap((WidgetStyleState.Disabled, DisabledDelta), (WidgetStyleState.Faulted, FaultedDelta)),
    };

    private static readonly Seq<WidgetRole> Stroked = [WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview];

    private static WidgetTransition Over(double milliseconds) => new(Duration.FromMilliseconds(milliseconds));

    internal static Option<WidgetPaint> Toward(ColorBinding target, double amount) => Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(target, amount)));

    // --- [SHEETS]

    public static WidgetStyleSheet Empty { get; } = new(HashMap<(WidgetRole, Option<uint>), WidgetStyle>());

    public static WidgetStyleSheet Base =>
        new(toHashMap(
            toSeq(WidgetRole.Items).Map(static role => Row(role, role.Style()))
            + Seq(Row(WidgetRole.Marquee, 1u, new WidgetStyle {
                Stroke = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingStrokeColor))),
                Fill = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingFillColor))),
            }))
            + toSeq(Enum.GetValues<WidgetColor>()).Map(static (member, index) =>
                Row(WidgetRole.Handle, (uint)index, new WidgetStyle { Stroke = Some<WidgetPaint>(new ColorBinding.Inherit(new ThemeKey.Widget(member), [Legible(3d)])) }))
            + Seq(nameof(GumballSettings.XAxisColor), nameof(GumballSettings.YAxisColor), nameof(GumballSettings.ZAxisColor)).Map(static (member, index) =>
                Row(WidgetRole.Axis, (uint)index, new WidgetStyle { Stroke = Some<WidgetPaint>(Setting(typeof(GumballSettings), member, Legible(3d))) }))));

    public WidgetStyle this[WidgetRole role, Option<uint> series] =>
        new WidgetStyle { Preview = Styles.Find((WidgetRole.Preview, Option<uint>.None)).Bind(static preview => preview.Stroke) }
            .Combine(Styles.Find((role, Option<uint>.None)).IfNone(WidgetStyle.Empty))
            .Combine(series.Bind(held => Styles.Find((role, Some(held)))).IfNone(WidgetStyle.Empty));

    public WidgetStyleSheet Combine(WidgetStyleSheet other) => new(Styles.Union(other.Styles, Merge: static (_, under, over) => under.Combine(over)));

    public WidgetStyleSheet Tinted(ColorBinding paint) =>
        Combine(new WidgetStyleSheet(toHashMap(
            Stroked.Map(role => Row(role, Option<uint>.None, new WidgetStyle { Stroke = Some<WidgetPaint>(paint.With(Legible(3d))) }))
            + Seq(Row(WidgetRole.TickLabel, Option<uint>.None, new WidgetStyle { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, Option<uint> series, WidgetStyle style) => ((role, series), style);

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, WidgetStyle style) => Row(role, Option<uint>.None, style);

    internal static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));
}

internal sealed record StyleEnvironment(
    HashMap<ThemeKey, Unicolour> Palette,
    Unicolour View,
    Unicolour Panel,
    AccessibilityDisplay Accessibility,
    HashMap<(float Blur, float Alpha, float Corner), RasmRhinoHandle> Shadows,
    float PickboxRadius,
    string Face,
    (double X1, double Y1, double X2, double Y2) Ease) {
    public bool Dark => ColorModifier.IsDark(View);

    public Fin<RasmRhinoColor> Color(ColorBinding binding, Unicolour on, double floor, bool opaque) =>
        RhinoTheme.Resolved(binding, Palette, on, floor).Map(color => new RasmRhinoColor {
            argb = unchecked((uint)RhinoTheme.ToColor(opaque ? on.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color).ToArgb()),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
internal static class Styles {

    // --- [ENVIRONMENTS]

    private static readonly Atom<HashMap<(float Blur, float Alpha, float Corner), RasmRhinoHandle>> Shadows = Atom(HashMap<(float, float, float), RasmRhinoHandle>());

    internal static IO<(StyleEnvironment First, StyleEnvironment Alternate)> Environments(Seq<WidgetStyle> styles) =>
        from palette in RhinoTheme.HostPalette
        from view in IO.lift(palette.Find(WidgetStyleSheet.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, WidgetStyleSheet.ViewportBackground)))
        from panel in IO.lift(palette.Find(WidgetStyleSheet.PanelBackground).ToFin(Fault.Of(RhinoReason.Missing, WidgetStyleSheet.PanelBackground)))
        from other in IO.lift(() => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(darkMode: !ColorModifier.IsDark(view)).ViewportBackgroundColor))
        from accessibility in IHostPlatform.Current.Accessibility
        from host in IO.lift(static () => (PickboxRadius: (float)ModelAidSettings.MousePickboxRadius, Face: AppearanceSettings.DefaultFontFaceName, Ease: Eased()))
        from shadows in accessibility.ReduceTransparency
            ? IO.pure(HashMap<(float, float, float), RasmRhinoHandle>())
            : styles.Choose(static style => style.Shadow.Map(shadow => (Blur: shadow.Blur, Alpha: shadow.Alpha, Corner: CornerOf(style))))
                .Distinct()
                .Traverse(static key => Shadowed(key))
                .As()
                .Map(static held => toHashMap(held))
        select new StyleEnvironment(palette, view, panel, accessibility, shadows, host.PickboxRadius, host.Face, host.Ease) switch {
            var first => (first, first with { View = other }),
        };

    private static IO<((float Blur, float Alpha, float Corner) Key, RasmRhinoHandle Image)> Shadowed((float Blur, float Alpha, float Corner) key) =>
        Shadows.Value.Find(key).Match(
            Some: image => IO.pure((key, image)),
            None: () => (from shape in Blurred(key.Blur, key.Alpha, key.Corner)
                         from image in shape.Acquire()
                         from held in IO.lift(() => Shadows.Swap(known => known.AddOrUpdate(key, image)))
                         from forgotten in Products.Released(IO.lift(() => ignore(Shadows.Swap(known => known.Remove(key)))))
                         select (key, image)).Scoped());

    private static IO<DisplayImage> Blurred(float blur, float alpha, float corner) =>
        IO.lift(() => {
            float scale = (float)NSScreen.Screens.Max(static screen => screen.BackingScaleFactor);
            int slice = (int)MathF.Ceiling((blur + corner) * scale);
            int side = (2 * slice) + 1;
            float round = corner * scale;
            float edge = slice - round;
            float reach = side + (6f * blur * scale);
            float away = (2f * side) + reach;
            byte[] pixels = new byte[side * side * 4];
            using CGColorSpace? space = CGColorSpace.CreateSrgb();
            using CGBitmapContext context = new(pixels, side, side, 8, side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
            using NSColor shadow = NSColor.Shadow.ColorWithAlphaComponent(alpha);
            foreach ((bool right, bool far) in Seq((false, false), (true, false), (false, true), (true, true))) {
                using CGPath shape = new();
                shape.AddRoundedRect(new CGRect((right ? side - edge - reach : edge) + away, far ? side - edge - reach : edge, reach, reach), round, round);
                context.SaveState();
                context.ClipToRect(new CGRect(right ? slice + 1f : 0f, far ? slice + 1f : 0f, right ? slice : slice + 1f, far ? slice : slice + 1f));
                context.SetShadow(new CGSize(-away, 0f), blur * scale, shadow.CGColor);
                context.AddPath(shape);
                context.FillPath();
                context.RestoreState();
            }
            return (DisplayImage)new DisplayImage.Pixels(pixels, new(side, side));
        });

    private static (double X1, double Y1, double X2, double Y2) Eased() {
        using CAMediaTimingFunction curve = CAMediaTimingFunction.FromName(CAMediaTimingFunction.EaseOut);
        return (curve.GetControlPoint(1), curve.GetControlPoint(2)) switch {
            var (first, second) => (first.X, first.Y, second.X, second.Y),
        };
    }

    internal static RasmRhinoTransition Transition(WidgetTransition transition, StyleEnvironment environment) =>
        transition.Curve.IfNone(environment.Ease) switch {
            var (x1, y1, x2, y2) => new RasmRhinoTransition { seconds = environment.Accessibility.ReduceMotion ? 0d : transition.Over.TotalSeconds, x1 = x1, y1 = y1, x2 = x2, y2 = y2 },
        };

    private static float CornerOf(WidgetStyle style) => style.Corner.Bind(static corner => corner is Scalar.Constant(var value) ? Some((float)value) : None).IfNone(0f);

    // --- [ROWS]

    extension(DisplayList list) {
        internal Fin<RasmRhinoStyle> Style(WidgetStyle style, StyleEnvironment environment, Unicolour on) =>
            (style with { States = HashMap<WidgetStyleState, WidgetStyle>() }) switch {
                var idle => (
                    (State: RasmRhinoStyleState.Idle, Style: idle).Cons(toSeq(WidgetStyleState.Items).Map(state => (State: state.Lowered, Style: idle.Combine(style.States.Find(state).IfNone(WidgetStyle.Empty)))))
                        .Traverse(entered => list.Surface(idle, entered.Style, entered.State, environment, on).Map(surface => (entered.State, Surface: surface)))
                        .As(),
                    list.Paint(style.Preview, None, environment, on, Floor(environment, 4.5d), opaque: false))
                    .Apply((surfaces, preview) => {
                        RasmRhinoStyle lowered = new() {
                            preview = preview,
                            shadow = style.Shadow.Bind(cast => environment.Shadows.Find((cast.Blur, cast.Alpha, CornerOf(style))).Map(image =>
                                new RasmRhinoShadow { image = image, offset = new(cast.X, cast.Y), blur = cast.Blur })).IfNone(new RasmRhinoShadow()),
                            font = list.Fonts.Interned(new RasmRhinoFont {
                                family = list.Lowered(style.Face.IfNone(environment.Face)),
                                weight = style.Weight.IfNone(Font.FontWeight.Normal),
                                style = style.Slant.IfNone(Font.FontStyle.Upright),
                                stretch = style.Stretch.IfNone(Font.FontStretch.Medium),
                            }),
                            inset_x = style.Inset.Map(static inset => inset.X).IfNone(0f),
                            inset_y = style.Inset.Map(static inset => inset.Y).IfNone(0f),
                            gap = style.Gap.IfNone(0f),
                            pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
                            occluded_opacity = style.OccludedOpacity.IfNone(0f),
                            inactive_opacity = style.InactiveOpacity.IfNone(1f),
                            inactive_width = style.InactiveWidth.IfNone(1f),
                            ghosted_opacity = style.GhostedOpacity.IfNone(0f),
                            fade_low = style.Fade.Map(static fade => fade.Low).IfNone(0f),
                            fade_high = style.Fade.Map(static fade => fade.High).IfNone(0f),
                            tracking = style.Tracking.IfNone(0f),
                            point_style = style.Point.IfNone(PointStyle.Simple),
                            flags = style.Uppercase.Exists(static uppercase => uppercase) ? RasmRhinoStyleFlagBits.Uppercase : default,
                        };
                        foreach ((RasmRhinoStyleState state, RasmRhinoStateStyle surface) in surfaces)
                            lowered.states[(int)state] = surface;
                        return lowered;
                    })
                    .As(),
            };

        internal Fin<RasmRhinoGradient> Fill(Gradient gradient, StyleEnvironment environment, Unicolour on) =>
            list.StopRows(gradient.Stops, environment, on, Floor(environment, 4.5d), opaque: false).Map(stops => new RasmRhinoGradient {
                from = list.Lowered(gradient.From),
                to = list.Lowered(gradient.To),
                repeat = list.Lowered(gradient.Repeat),
                stops = stops,
                type = gradient.Type,
            });

        private Fin<RasmRhinoStateStyle> Surface(WidgetStyle idle, WidgetStyle state, RasmRhinoStyleState entered, StyleEnvironment environment, Unicolour on) =>
            (environment.Accessibility.DifferentiateWithoutColor && entered is RasmRhinoStyleState.Hover or RasmRhinoStyleState.Pressed or RasmRhinoStyleState.Selected) switch {
                var marked => (
                        list.Paint(state.Fill, idle.Fill, environment, on, Floor(environment, 4.5d), (environment.Accessibility.ReduceTransparency || environment.Accessibility.IncreaseContrast) && state.Ink.IsSome),
                        list.Paint(state.Stroke, idle.Stroke, environment, on, Floor(environment, 4.5d), opaque: false),
                        list.Paint(state.Ink, idle.Ink, environment, on, Floor(environment, 7d), opaque: false),
                        list.Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetStyleSheet.GroundHalo) : state.Halo, idle.Halo, environment, on, Floor(environment, 4.5d), opaque: false))
                    .Apply((fill, stroke, ink, halo) => new RasmRhinoStateStyle {
                        fill = fill,
                        stroke = stroke,
                        ink = ink,
                        halo = halo,
                        width = list.Lowered(Plus(Times(state.Width.IfNone(0d), marked ? Math.Max(state.WidthFactor.IfNone(1d), 1.5d) : state.WidthFactor.IfNone(1d)), environment.Accessibility.IncreaseContrast ? 0.5d : 0d)),
                        scale = list.Lowered(state.Scale.IfNone(1d)),
                        opacity = list.Lowered(state.Opacity.IfNone(1d) switch {
                            var stated => stated is Scalar.Constant(> 0d and < 1d) && (environment.Accessibility.ReduceTransparency || environment.Accessibility.IncreaseContrast) ? 1d : stated,
                        }),
                        extent = list.Lowered(state.Extent.IfNone(0d)),
                        inner = list.Lowered(state.Inner.IfNone(0d)),
                        corner = list.Lowered(state.Corner.IfNone(0d)),
                        font_size = list.Lowered(state.FontSize.IfNone(0d)),
                        transition = state.Transition.Map(timing => Transition(timing, environment)).IfNone(new RasmRhinoTransition()),
                        halo_width = state.HaloWidth.IfNone(marked ? 1f : 0f) + (environment.Accessibility.IncreaseContrast ? 0.5f : 0f),
                        dash_on = state.Dash.Map(static dash => dash.On).IfNone(0f),
                        dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0f),
                    })
                    .As(),
            };

        private Fin<RasmRhinoPaint> Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, Unicolour on, double floor, bool opaque) =>
            paint.Match(
                Some: held => held.Switch(
                    (List: list, Idle: idle, StyleEnvironment: environment, On: on, Floor: floor, Opaque: opaque),
                    @fixed: static (state, painted) => state.StyleEnvironment.Color(painted.Color, state.On, state.Floor, state.Opaque).Map(static color => new RasmRhinoPaint { color = color }),
                    hsv: static (state, painted) => new RasmRhinoPaint { color_components = state.List.Hued(painted) },
                    ramp: static (state, painted) => state.List.StopRows(painted.Stops, state.StyleEnvironment, state.On, state.Floor, state.Opaque).Map(stops => new RasmRhinoPaint { at = state.List.Lowered(painted.At), stops = stops }),
                    shifted: static (state, painted) => state.List.Paint(
                        state.Idle.Map(prior => prior is WidgetPaint.Fixed(var color) ? new WidgetPaint.Fixed(color.With(painted.By)) : prior), None, state.StyleEnvironment, state.On, state.Floor, state.Opaque)),
                None: static () => new RasmRhinoPaint());

        private Fin<RasmRhinoRange> StopRows(Seq<GradientStop> stops, StyleEnvironment environment, Unicolour on, double floor, bool opaque) =>
            stops.Traverse(stop => stop.Color.Match(
                    Left: binding => environment.Color(binding, on, floor, opaque).Map(color => new RasmRhinoStop { position = list.Lowered(stop.Position), color = color }),
                    Right: hsv => new RasmRhinoStop { position = list.Lowered(stop.Position), color_components = list.Hued(hsv) }))
                .As()
                .Map(rows => list.Stops.Add(rows, static row => row));

        private RasmRhinoRange Hued(WidgetPaint.Hsv paint) => list.Scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), list.Lowered);
    }

    private static double Floor(StyleEnvironment environment, double raised) => environment.Accessibility.IncreaseContrast ? raised : 0d;

    private static Scalar Times(Scalar scalar, double factor) =>
        factor is 1d ? scalar : scalar is Scalar.Constant(var value) ? value * factor : scalar * factor;

    private static Scalar Plus(Scalar scalar, double amount) =>
        amount is 0d ? scalar : scalar is Scalar.Constant(var value) ? value + amount : scalar + amount;
}
