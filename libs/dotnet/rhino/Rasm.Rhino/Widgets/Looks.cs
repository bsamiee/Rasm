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
    public static readonly WidgetRole Handle = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize * 5d), Fill = Some<WidgetPaint>(WidgetSheet.Ground), Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1.75d), Behind = 0.30f,
        When = HashMap((WidgetCondition.Pressed, new WidgetLook { Fill = Some<WidgetPaint>(WidgetSheet.Pressing) })),
    }));
    public static readonly WidgetRole Axis = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1.75d), Extent = Some<Scalar>(GumballSettings.TipLength), Inner = Some<Scalar>(GumballSettings.TipWidth), Behind = 1f,
    }));
    public static readonly WidgetRole Line = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook { Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1.5d), Behind = 0.30f }));
    public static readonly WidgetRole Trace = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook { Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1d), Behind = 0.30f }));
    public static readonly WidgetRole Guide = new(static () =>
        WidgetSheet.ViewportStates.Combine(new WidgetLook { Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1d), Dash = (4f, 4f), Behind = 0.30f }));
    public static readonly WidgetRole Sweep = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.16d), Behind = 0.30f, When = HashMap((WidgetCondition.Pressed, new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook { Stroke = Some<WidgetPaint>(WidgetSheet.Feedback), Width = Some<Scalar>(1d) }));
    public static readonly WidgetRole Tick = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(1.25d), Halo = WidgetSheet.Tint(WidgetSheet.Ground, 0.75d), Behind = 0.30f,
    }));
    public static readonly WidgetRole TickLabel = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Ink = Some<WidgetPaint>(WidgetSheet.Ink), FontSize = Some<Scalar>(11d), Fill = WidgetSheet.Tint(WidgetSheet.Ground, 0.86d), Stroke = WidgetSheet.Tint(WidgetSheet.Ink, 0.12d), Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(3d), Inset = (4f, 2f), Behind = 0.30f,
    }));
    public static readonly WidgetRole Readout = new(static () => WidgetSheet.FloatingStates);
    public static readonly WidgetRole Snap = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Stroke = Some<WidgetPaint>(WidgetSheet.Tracking), Width = Some<Scalar>(1d), Dash = (3f, 3f), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d), Opacity = Some<Scalar>(0.45d),
        When = HashMap((WidgetCondition.Selected, new WidgetLook {
            Fill = Some<WidgetPaint>(WidgetSheet.Captured), Stroke = Some<WidgetPaint>(WidgetSheet.Captured), Halo = Some<WidgetPaint>(WidgetSheet.GroundHalo), Extent = Some<Scalar>(6d), Opacity = Some<Scalar>(1d),
        })),
    }));
    public static readonly WidgetRole Modified = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Point = PointStyle.RoundControlPoint, Extent = Some(Scalar.PointSize), Fill = Some<WidgetPaint>(WidgetSheet.Modified), Stroke = Some<WidgetPaint>(WidgetSheet.Modified), Width = Some<Scalar>(1d),
        Behind = 0.30f,
    }));
    public static readonly WidgetRole Marquee = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Stroke = Some<WidgetPaint>(WidgetSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowStrokeColor))),
        Fill = Some<WidgetPaint>(WidgetSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowFillColor))),
        Width = Some<Scalar>(1d), Behind = 1f,
    }));
    public static readonly WidgetRole Candidate = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Stroke = Some<WidgetPaint>(WidgetSheet.Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.EditCandidateColor))),
    }));
    public static readonly WidgetRole Falloff = new(static () => WidgetSheet.ViewportStates.Combine(new WidgetLook {
        Fill = Some<WidgetPaint>(WidgetSheet.Setting(typeof(SoftTransformSettings), nameof(SoftTransformSettings.FalloffColor))), Behind = 0.30f,
    }));
    public static readonly WidgetRole Tooltip = new(static () => WidgetSheet.FloatingStates.Combine(new WidgetLook {
        Fill = Some<WidgetPaint>(WidgetSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.BackgroundColor))),
        Ink = Some<WidgetPaint>(WidgetSheet.Setting(typeof(CursorTooltipSettings), nameof(CursorTooltipSettings.TextColor))),
    }));
    public static readonly WidgetRole Panel = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook {
        Fill = WidgetSheet.Tint(WidgetSheet.Ground, 0.92d), Stroke = WidgetSheet.Tint(WidgetSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(10d), Inset = (12f, 12f), Gap = 6f,
    }));
    public static readonly WidgetRole Title = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook { FontSize = Some<Scalar>(13d), Weight = Font.FontWeight.Semibold }));
    public static readonly WidgetRole Section = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook { FontSize = Some<Scalar>(11d), Ink = WidgetSheet.Tint(WidgetSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Caption = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook { Ink = WidgetSheet.Tint(WidgetSheet.Ink, 0.72d) }));
    public static readonly WidgetRole Field = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook {
        Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.06d), Stroke = WidgetSheet.Tint(WidgetSheet.Ink, 0.14d), Width = Some<Scalar>(1d), Corner = Some<Scalar>(4d),
    }));
    public static readonly WidgetRole Track = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.14d) }));
    public static readonly WidgetRole Span = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook {
        Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.26d), Stroke = Some<WidgetPaint>(WidgetSheet.Ink), Width = Some<Scalar>(2d),
        When = HashMap(
            (WidgetCondition.Selected, new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.38d) }),
            (WidgetCondition.Pressed, new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.38d) })),
    }));
    public static readonly WidgetRole Segment = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook {
        Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.21d), Corner = Some<Scalar>(3d), When = HashMap((WidgetCondition.Selected, new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.29d) })),
    }));
    public static readonly WidgetRole Button = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook { Fill = WidgetSheet.Tint(WidgetSheet.Ink, 0.21d), Corner = Some<Scalar>(4d) }));
    public static readonly WidgetRole Primary = new(static () => WidgetSheet.PanelStates.Combine(new WidgetLook {
        Fill = Some<WidgetPaint>(WidgetSheet.Ink), Ink = Some<WidgetPaint>(WidgetSheet.Ground), Corner = Some<Scalar>(4d),
        When = HashMap(
            (WidgetCondition.Hover, new WidgetLook { Fill = WidgetSheet.Toward(WidgetSheet.Ground, 0.10d) }),
            (WidgetCondition.Pressed, new WidgetLook { Fill = WidgetSheet.Toward(WidgetSheet.Ground, 0.18d) })),
    }));

    [UseDelegateFromConstructor]
    internal partial WidgetLook Look();
}

[SmartEnum]
public sealed partial class WidgetCondition {
    public static readonly WidgetCondition Hover = new(RasmRhinoStyleState.Hover);
    public static readonly WidgetCondition Pressed = new(RasmRhinoStyleState.Pressed);
    public static readonly WidgetCondition Selected = new(RasmRhinoStyleState.Selected);
    public static readonly WidgetCondition Focused = new(RasmRhinoStyleState.Focused);
    public static readonly WidgetCondition Disabled = new(RasmRhinoStyleState.Disabled);
    public static readonly WidgetCondition Faulted = new(RasmRhinoStyleState.Faulted);

    internal RasmRhinoStyleState State { get; }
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

public sealed record WidgetMotion(Duration Over) {
    public Option<(double X1, double Y1, double X2, double Y2)> Curve { get; init; }
}

public sealed record WidgetLook : Monoid<WidgetLook> {

    // --- [PAINTS]

    public Option<WidgetPaint> Stroke { get; init; }
    public Option<WidgetPaint> Fill { get; init; }
    public Option<WidgetPaint> Ink { get; init; }
    public Option<WidgetPaint> Halo { get; init; }
    public Option<WidgetPaint> Preview { get; init; }
    public Option<WidgetShadow> Shadow { get; init; }
    public Option<Scalar> Opacity { get; init; }
    public Option<float> Behind { get; init; }
    public Option<float> Subdued { get; init; }
    public Option<float> SubduedWidth { get; init; }
    public Option<float> Ghost { get; init; }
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
    public Option<float> Reach { get; init; }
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
    public Option<bool> Upper { get; init; }

    // --- [STATES]

    public Option<WidgetMotion> Motion { get; init; }
    public HashMap<WidgetCondition, WidgetLook> When { get; init; }

    // --- [COMPOSITION]

    public static WidgetLook Empty { get; } = new();

    public WidgetLook Combine(WidgetLook other) =>
        new() {
            Stroke = other.Stroke | Stroke,
            Fill = other.Fill | Fill,
            Ink = other.Ink | Ink,
            Halo = other.Halo | Halo,
            Preview = other.Preview | Preview,
            Shadow = other.Shadow | Shadow,
            Opacity = other.Opacity | Opacity,
            Behind = other.Behind | Behind,
            Subdued = other.Subdued | Subdued,
            SubduedWidth = other.SubduedWidth | SubduedWidth,
            Ghost = other.Ghost | Ghost,
            Fade = other.Fade | Fade,
            Width = other.Width | Width,
            WidthFactor = other.WidthFactor | WidthFactor,
            HaloWidth = other.HaloWidth | HaloWidth,
            Dash = other.Dash | Dash,
            Extent = other.Extent | Extent,
            Inner = other.Inner | Inner,
            Scale = other.Scale | Scale,
            Corner = other.Corner | Corner,
            Reach = other.Reach | Reach,
            Inset = other.Inset | Inset,
            Gap = other.Gap | Gap,
            Point = other.Point | Point,
            Face = other.Face | Face,
            FontSize = other.FontSize | FontSize,
            Weight = other.Weight | Weight,
            Slant = other.Slant | Slant,
            Stretch = other.Stretch | Stretch,
            Tracking = other.Tracking | Tracking,
            Upper = other.Upper | Upper,
            Motion = other.Motion | Motion,
            When = When.Union(other.When, Merge: static (_, under, over) => under.Combine(over)),
        };
}

public sealed record WidgetSheet(HashMap<(WidgetRole Role, Option<uint> Series), WidgetLook> Looks) : Monoid<WidgetSheet> {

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

    internal static ColorBinding Setting(Type owner, string member, params Seq<ColorModifier> modifiers) => new ColorBinding.Inherit(new ThemeKey.Setting(owner, member), modifiers);

    private static ColorBinding Text(ColorModifier legible) =>
        new ColorBinding.Inherit(new ThemeKey.Entry(Zone.Content, RhinoTheme.Combine(owner: null, nameof(ThemeZone.Text), nameof(TextThemeElement.Enabled))), [legible]);

    private static ColorModifier Legible(double ratio) => new ColorModifier.Legible(new ThemeKey.Ground(), ratio);

    private static ColorModifier Alpha(double alpha) => new ColorModifier.Adjust(ColorChannel.Alpha, alpha);

    // --- [STATES]

    internal static WidgetMotion ValueMotion { get; } = Over(150d);

    private static readonly WidgetLook DisabledDelta = new() {
        Fill = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Stroke = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Ink = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Halo = Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(Ground, 0.7d))),
        Opacity = Some<Scalar>(0.48d),
    };

    private static readonly WidgetLook FaultedDelta = new() { Stroke = Some<WidgetPaint>(Pressing), Dash = (3f, 2f), WidthFactor = 1.5d, Motion = Over(80d) };

    internal static readonly WidgetLook ViewportStates = new() {
        Halo = Some<WidgetPaint>(GroundHalo),
        HaloWidth = 1f,
        Subdued = 0.32f,
        SubduedWidth = 0.75f,
        Ghost = 0.40f,
        Motion = ValueMotion,
        When = HashMap(
            (WidgetCondition.Hover, new WidgetLook { WidthFactor = 1.5d, Scale = Some<Scalar>(1.15d), Motion = Over(120d) }),
            (WidgetCondition.Pressed, new WidgetLook { WidthFactor = 1.5d, Scale = Some<Scalar>(1.15d), Stroke = Some<WidgetPaint>(Pressing), Motion = Over(80d) }),
            (WidgetCondition.Selected, new WidgetLook {
                Stroke = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, Accent, Ink)),
                Halo = Some<WidgetPaint>(new ColorBinding.Contrasting(Accent, 3d, GroundHalo, Accent)),
                HaloWidth = 2f,
                Motion = Over(120d),
            }),
            (WidgetCondition.Focused, new WidgetLook { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Halo = Some<WidgetPaint>(Ground), Motion = Over(100d) }),
            (WidgetCondition.Disabled, DisabledDelta),
            (WidgetCondition.Faulted, FaultedDelta)),
    };

    internal static readonly WidgetLook PanelStates = new() {
        Ink = Some<WidgetPaint>(Ink),
        Extent = Some<Scalar>(22d),
        FontSize = Some<Scalar>(12d),
        Subdued = 0.32f,
        Ghost = 0.40f,
        Motion = Over(150d),
        When = HashMap(
            (WidgetCondition.Hover, new WidgetLook { Fill = Toward(Ink, 0.06d), Stroke = Toward(Ink, 0.06d), Motion = Over(120d) }),
            (WidgetCondition.Pressed, new WidgetLook { Fill = Toward(Ink, 0.12d), Stroke = Toward(Ink, 0.12d), Motion = Over(80d) }),
            (WidgetCondition.Focused, new WidgetLook { Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Motion = Over(100d) }),
            (WidgetCondition.Disabled, DisabledDelta),
            (WidgetCondition.Faulted, FaultedDelta)),
    };

    internal static readonly WidgetLook FloatingStates = new() {
        Fill = Some<WidgetPaint>(PanelGround.With(Alpha(0.92d))),
        Stroke = Some<WidgetPaint>(PanelInk.With(Alpha(0.14d))),
        Ink = Some<WidgetPaint>(PanelInk),
        Width = Some<Scalar>(1d),
        Corner = Some<Scalar>(6d),
        Inset = (6f, 6f),
        Gap = 12f,
        FontSize = Some<Scalar>(12d),
        Motion = Over(150d),
        When = HashMap((WidgetCondition.Disabled, DisabledDelta), (WidgetCondition.Faulted, FaultedDelta)),
    };

    private static readonly Seq<WidgetRole> Stroked = [WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview];

    private static WidgetMotion Over(double milliseconds) => new(Duration.FromMilliseconds(milliseconds));

    internal static Option<WidgetPaint> Toward(ColorBinding target, double amount) => Some<WidgetPaint>(new WidgetPaint.Shifted(new ColorModifier.Mix(target, amount)));

    // --- [SHEETS]

    public static WidgetSheet Empty { get; } = new(HashMap<(WidgetRole, Option<uint>), WidgetLook>());

    public static WidgetSheet Base =>
        new(toHashMap(
            toSeq(WidgetRole.Items).Map(static role => Row(role, role.Look()))
            + Seq(Row(WidgetRole.Marquee, 1u, new WidgetLook {
                Stroke = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingStrokeColor))),
                Fill = Some<WidgetPaint>(Setting(typeof(AppearanceSettings), nameof(AppearanceSettings.SelectionWindowCrossingFillColor))),
            }))
            + toSeq(Enum.GetValues<WidgetColor>()).Map(static (member, index) =>
                Row(WidgetRole.Handle, (uint)index, new WidgetLook { Stroke = Some<WidgetPaint>(new ColorBinding.Inherit(new ThemeKey.Widget(member), [Legible(3d)])) }))
            + Seq(nameof(GumballSettings.XAxisColor), nameof(GumballSettings.YAxisColor), nameof(GumballSettings.ZAxisColor)).Map(static (member, index) =>
                Row(WidgetRole.Axis, (uint)index, new WidgetLook { Stroke = Some<WidgetPaint>(Setting(typeof(GumballSettings), member, Legible(3d))) }))));

    public WidgetLook this[WidgetRole role, Option<uint> series] =>
        new WidgetLook { Preview = Looks.Find((WidgetRole.Preview, Option<uint>.None)).Bind(static preview => preview.Stroke) }
            .Combine(Looks.Find((role, Option<uint>.None)).IfNone(WidgetLook.Empty))
            .Combine(series.Bind(held => Looks.Find((role, Some(held)))).IfNone(WidgetLook.Empty));

    public WidgetSheet Combine(WidgetSheet other) => new(Looks.Union(other.Looks, Merge: static (_, under, over) => under.Combine(over)));

    public WidgetSheet Tinted(ColorBinding paint) =>
        Combine(new WidgetSheet(toHashMap(
            Stroked.Map(role => Row(role, Option<uint>.None, new WidgetLook { Stroke = Some<WidgetPaint>(paint.With(Legible(3d))) }))
            + Seq(Row(WidgetRole.TickLabel, Option<uint>.None, new WidgetLook { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetLook Look) Row(WidgetRole role, Option<uint> series, WidgetLook look) => ((role, series), look);

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetLook Look) Row(WidgetRole role, WidgetLook look) => Row(role, Option<uint>.None, look);

    internal static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));
}

internal sealed record Backdrop(
    HashMap<ThemeKey, Unicolour> Palette,
    Unicolour View,
    Unicolour Panel,
    AccessibilityDisplay Accessibility,
    HashMap<(float Blur, float Alpha, float Corner), RasmRhinoHandle> Shadows,
    float Reach,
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
internal static class Looks {

    // --- [BACKDROPS]

    private static readonly Atom<HashMap<(float Blur, float Alpha, float Corner), RasmRhinoHandle>> Shadows = Atom(HashMap<(float, float, float), RasmRhinoHandle>());

    internal static IO<(Backdrop First, Backdrop Alternate)> Backdrops(Seq<WidgetLook> looks) =>
        from palette in RhinoTheme.HostPalette
        from view in IO.lift(palette.Find(WidgetSheet.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, WidgetSheet.ViewportBackground)))
        from panel in IO.lift(palette.Find(WidgetSheet.PanelBackground).ToFin(Fault.Of(RhinoReason.Missing, WidgetSheet.PanelBackground)))
        from other in IO.lift(() => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(darkMode: !ColorModifier.IsDark(view)).ViewportBackgroundColor))
        from accessibility in IHostPlatform.Current.Accessibility
        from host in IO.lift(static () => (Reach: (float)ModelAidSettings.MousePickboxRadius, Face: AppearanceSettings.DefaultFontFaceName, Ease: Eased()))
        from shadows in accessibility.ReduceTransparency
            ? IO.pure(HashMap<(float, float, float), RasmRhinoHandle>())
            : looks.Choose(static look => look.Shadow.Map(shadow => (Blur: shadow.Blur, Alpha: shadow.Alpha, Corner: CornerOf(look))))
                .Distinct()
                .Traverse(key => Shadowed(key))
                .As()
                .Map(static held => toHashMap(held))
        select new Backdrop(palette, view, panel, accessibility, shadows, host.Reach, host.Face, host.Ease) switch {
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

    internal static RasmRhinoTransition Transition(WidgetMotion motion, Backdrop backdrop) =>
        motion.Curve.IfNone(backdrop.Ease) switch {
            var (x1, y1, x2, y2) => new RasmRhinoTransition { seconds = backdrop.Accessibility.ReduceMotion ? 0d : motion.Over.TotalSeconds, x1 = x1, y1 = y1, x2 = x2, y2 = y2 },
        };

    private static float CornerOf(WidgetLook look) => look.Corner.Bind(static corner => corner is Scalar.Constant(var value) ? Some((float)value) : None).IfNone(0f);

    // --- [ROWS]

    extension(DisplayPools pools) {
        internal Fin<RasmRhinoStyle> Style(WidgetLook look, Backdrop backdrop, Unicolour on) =>
            (look with { When = HashMap<WidgetCondition, WidgetLook>() }) switch {
                var idle => (
                    (State: RasmRhinoStyleState.Idle, Look: idle).Cons(toSeq(WidgetCondition.Items).Map(condition => (condition.State, Look: idle.Combine(look.When.Find(condition).IfNone(WidgetLook.Empty)))))
                        .Traverse(entered => pools.Surface(idle, entered.Look, entered.State, backdrop, on).Map(surface => (entered.State, Surface: surface)))
                        .As(),
                    pools.Paint(look.Preview, None, backdrop, on, Floor(backdrop, 4.5d), opaque: false))
                    .Apply((surfaces, preview) => {
                        RasmRhinoStyle style = new() {
                            preview = preview,
                            shadow = look.Shadow.Bind(cast => backdrop.Shadows.Find((cast.Blur, cast.Alpha, CornerOf(look))).Map(image =>
                                new RasmRhinoShadow { image = image, offset = new(cast.X, cast.Y), blur = cast.Blur })).IfNone(new RasmRhinoShadow()),
                            font = pools.Fonts.Interned(new RasmRhinoFont {
                                family = pools.Lowered(look.Face.IfNone(backdrop.Face)),
                                weight = look.Weight.IfNone(Font.FontWeight.Normal),
                                style = look.Slant.IfNone(Font.FontStyle.Upright),
                                stretch = look.Stretch.IfNone(Font.FontStretch.Medium),
                            }),
                            inset_x = look.Inset.Map(static inset => inset.X).IfNone(0f),
                            inset_y = look.Inset.Map(static inset => inset.Y).IfNone(0f),
                            gap = look.Gap.IfNone(0f),
                            reach = look.Reach.IfNone(backdrop.Reach),
                            behind = look.Behind.IfNone(0f),
                            subdued = look.Subdued.IfNone(1f),
                            subdued_width = look.SubduedWidth.IfNone(1f),
                            ghost = look.Ghost.IfNone(0f),
                            fade_low = look.Fade.Map(static fade => fade.Low).IfNone(0f),
                            fade_high = look.Fade.Map(static fade => fade.High).IfNone(0f),
                            tracking = look.Tracking.IfNone(0f),
                            point_style = look.Point.IfNone(PointStyle.Simple),
                            flags = look.Upper.Exists(static upper => upper) ? RasmRhinoStyleFlagBits.Upper : 0,
                        };
                        foreach ((RasmRhinoStyleState state, RasmRhinoSurface surface) in surfaces)
                            style.states[(int)state] = surface;
                        return style;
                    })
                    .As(),
            };

        internal Fin<RasmRhinoGradient> Fill(Gradient gradient, Backdrop backdrop, Unicolour on) =>
            pools.StopRows(gradient.Stops, backdrop, on, Floor(backdrop, 4.5d), opaque: false).Map(stops => new RasmRhinoGradient {
                from = pools.Lowered(gradient.From),
                to = pools.Lowered(gradient.To),
                repeat = pools.Lowered(gradient.Repeat),
                stops = stops,
                type = gradient.Type,
            });

        private Fin<RasmRhinoSurface> Surface(WidgetLook idle, WidgetLook state, RasmRhinoStyleState entered, Backdrop backdrop, Unicolour on) =>
            (backdrop.Accessibility.DifferentiateWithoutColor && entered is RasmRhinoStyleState.Hover or RasmRhinoStyleState.Pressed or RasmRhinoStyleState.Selected) switch {
                var marked => (
                        pools.Paint(state.Fill, idle.Fill, backdrop, on, Floor(backdrop, 4.5d), (backdrop.Accessibility.ReduceTransparency || backdrop.Accessibility.IncreaseContrast) && state.Ink.IsSome),
                        pools.Paint(state.Stroke, idle.Stroke, backdrop, on, Floor(backdrop, 4.5d), opaque: false),
                        pools.Paint(state.Ink, idle.Ink, backdrop, on, Floor(backdrop, 7d), opaque: false),
                        pools.Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetSheet.GroundHalo) : state.Halo, idle.Halo, backdrop, on, Floor(backdrop, 4.5d), opaque: false))
                    .Apply((fill, stroke, ink, halo) => new RasmRhinoSurface {
                        fill = fill,
                        stroke = stroke,
                        ink = ink,
                        halo = halo,
                        width = pools.Lowered(Plus(Times(state.Width.IfNone(0d), marked ? Math.Max(state.WidthFactor.IfNone(1d), 1.5d) : state.WidthFactor.IfNone(1d)), backdrop.Accessibility.IncreaseContrast ? 0.5d : 0d)),
                        scale = pools.Lowered(state.Scale.IfNone(1d)),
                        opacity = pools.Lowered(state.Opacity.IfNone(1d) switch {
                            Scalar.Constant(> 0d and < 1d) when backdrop.Accessibility.ReduceTransparency || backdrop.Accessibility.IncreaseContrast => new Scalar.Constant(1d),
                            var stated => stated,
                        }),
                        extent = pools.Lowered(state.Extent.IfNone(0d)),
                        inner = pools.Lowered(state.Inner.IfNone(0d)),
                        corner = pools.Lowered(state.Corner.IfNone(0d)),
                        font_size = pools.Lowered(state.FontSize.IfNone(0d)),
                        transition = state.Motion.Map(motion => Transition(motion, backdrop)).IfNone(new RasmRhinoTransition()),
                        halo_width = state.HaloWidth.IfNone(marked ? 1f : 0f) + (backdrop.Accessibility.IncreaseContrast ? 0.5f : 0f),
                        dash_on = state.Dash.Map(static dash => dash.On).IfNone(0f),
                        dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0f),
                    })
                    .As(),
            };

        private Fin<RasmRhinoPaint> Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, Backdrop backdrop, Unicolour on, double floor, bool opaque) =>
            paint.Match(
                Some: held => held.Switch(
                    (Pools: pools, Idle: idle, Backdrop: backdrop, On: on, Floor: floor, Opaque: opaque),
                    @fixed: static (state, painted) => state.Backdrop.Color(painted.Color, state.On, state.Floor, state.Opaque).Map(static color => new RasmRhinoPaint { color = color }),
                    hsv: static (state, painted) => FinSucc(new RasmRhinoPaint { color_components = state.Pools.Hued(painted) }),
                    ramp: static (state, painted) => state.Pools.StopRows(painted.Stops, state.Backdrop, state.On, state.Floor, state.Opaque).Map(stops => new RasmRhinoPaint { at = state.Pools.Lowered(painted.At), stops = stops }),
                    shifted: static (state, painted) => state.Pools.Paint(
                        state.Idle.Map(prior => prior is WidgetPaint.Fixed(var color) ? new WidgetPaint.Fixed(color.With(painted.By)) : prior), None, state.Backdrop, state.On, state.Floor, state.Opaque)),
                None: static () => FinSucc(new RasmRhinoPaint()));

        private Fin<RasmRhinoRange> StopRows(Seq<GradientStop> stops, Backdrop backdrop, Unicolour on, double floor, bool opaque) =>
            stops.Traverse(stop => stop.Color.Match(
                    Left: binding => backdrop.Color(binding, on, floor, opaque).Map(color => new RasmRhinoStop { position = pools.Lowered(stop.Position), color = color }),
                    Right: hsv => FinSucc(new RasmRhinoStop { position = pools.Lowered(stop.Position), color_components = pools.Hued(hsv) })))
                .As()
                .Map(rows => pools.Stops.Add(rows, static row => row));

        private RasmRhinoRange Hued(WidgetPaint.Hsv paint) => pools.Scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), pools.Lowered);
    }

    private static double Floor(Backdrop backdrop, double raised) => backdrop.Accessibility.IncreaseContrast ? raised : 0d;

    private static Scalar Times(Scalar scalar, double factor) =>
        factor is 1d ? scalar : scalar is Scalar.Constant(var value) ? value * factor : scalar * factor;

    private static Scalar Plus(Scalar scalar, double amount) =>
        amount is 0d ? scalar : scalar is Scalar.Constant(var value) ? value + amount : scalar + amount;
}
