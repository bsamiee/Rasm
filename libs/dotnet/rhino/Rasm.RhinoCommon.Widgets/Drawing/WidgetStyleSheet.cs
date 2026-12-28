using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Theme;
using Wacton.Unicolour;
using static Rasm.RhinoCommon.Widgets.Drawing.WidgetStyleSheet;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WidgetRole {
    public static readonly WidgetRole Handle = new(ViewportStates.Combine(new WidgetStyle {
        Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(8.4d), Fill = Some<WidgetPaint>(ColorBinding.Ground), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d),
        OccludedOpacity = 1d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(10.8d), WidthFactor = 1d }),
            (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(12.4d), WidthFactor = 1d, Fill = Some<WidgetPaint>(Feedback) }),
            (WidgetStyleState.Faulted, new WidgetStyle { Extent = Some<Scalar>(12.4d), Fill = Some<WidgetPaint>(Refused) })),
    }));
    public static readonly WidgetRole Edge = new(ViewportStates.Combine(new WidgetStyle {
        Width = Some<Scalar>(2.2d), Cover = 1.2d, PickboxRadius = 8d, OccludedOpacity = 0.30d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), WidthFactor = 1d }),
            (WidgetStyleState.Pressed, new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), WidthFactor = 1d }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(2.2d) })),
    }));
    public static readonly WidgetRole Track = new(Along(1.4d, 0.95d) with { Cover = 2.5d });
    public static readonly WidgetRole Stop = new(Along(2d, 0.95d));
    public static readonly WidgetRole Travel = new(Along(3.2d, 1d));
    public static readonly WidgetRole Detent = new(Along(1.7d, 1d) with { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Reveal = WidgetReveal.Engaged });
    public static readonly WidgetRole Caught = new(Lettered(11.5d).Combine(Along(2.6d, 1d)) with {
        Stroke = Some<WidgetPaint>(Captured),
        Ink = Some<WidgetPaint>(Captured),
        Weight = Font.FontWeight.Semibold,
        Gap = 11d,
    });
    public static readonly WidgetRole Axis = new(ViewportStates with { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.75d), OccludedOpacity = 1d });
    public static readonly WidgetRole Line = new(ViewportStates with { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.5d), Cover = 0.5d, OccludedOpacity = 0.30d });
    public static readonly WidgetRole Trace = new(ViewportStates with { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1d), Cover = 0.5d, OccludedOpacity = 0.30d });
    public static readonly WidgetRole Guide = new(Trace.Style with { Dash = DashPattern.Of(5d, 4d), Width = Some<Scalar>(1.1d), Cover = 0.35d, Opacity = Some<Scalar>(0.62d) });
    public static readonly WidgetRole Sweep = new(ViewportStates.Combine(new WidgetStyle {
        Fill = Tint(WidgetStyleSheet.Ink, 0.16d), OccludedOpacity = 0.30d, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = Tint(WidgetStyleSheet.Ink, 0.24d) })),
    }));
    public static readonly WidgetRole Preview = new(ViewportStates with { Stroke = Some<WidgetPaint>(Feedback), Width = Some<Scalar>(1d) });
    public static readonly WidgetRole Tick = new(ViewportStates with { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.2d), OccludedOpacity = 0.30d });
    public static readonly WidgetRole TickLabel = new(Lettered(10.5d) with { Opacity = Some<Scalar>(0.72d), Gap = 3d });
    public static readonly WidgetRole Label = new(Lettered(11.5d) with { Gap = 11d });
    public static readonly WidgetRole Measure = new(Lettered(11.5d) with { Gap = 5d });
    public static readonly WidgetRole Content = new(new WidgetStyle { Ink = Some<WidgetPaint>(WidgetStyleSheet.Ink), Reveal = WidgetReveal.Always, OccludedOpacity = 1d, HaloWidth = 0d });
    public static readonly WidgetRole Tile = new(Lettered(11.5d).Combine(new WidgetStyle {
        Fill = Tint(WidgetStyleSheet.Ink, 0.07d), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.6d), HaloWidth = 0d, Reveal = WidgetReveal.Always, OccludedOpacity = 1d,
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Fill = Tint(WidgetStyleSheet.Ink, 0.24d), WidthFactor = 1d }),
            (WidgetStyleState.Selected, new WidgetStyle { Fill = Tint(WidgetStyleSheet.Ink, 0.86d), Stroke = Some<WidgetPaint>(ColorBinding.Ground), HaloWidth = 0d })),
    }));
    public static readonly WidgetRole Readout = new(FloatingStates);
    public static readonly WidgetRole Snap = new(ViewportStates.Combine(new WidgetStyle {
        Stroke = Some<WidgetPaint>(Tracking), Width = Some<Scalar>(1d), Dash = DashPattern.Of(3d, 3d), Point = PointStyle.RoundControlPoint, Extent = Some<Scalar>(3d),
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

public sealed record WidgetStyleSheet(HashMap<(WidgetRole Role, Option<uint> Series), WidgetStyle> Styles) : Monoid<WidgetStyleSheet> {

    // --- [PAINTS]

    internal static ThemeKey PanelBackground { get; } = new ThemeKey.Entry($"{nameof(Rhino.UI.ThemeSettings.Content)}.{nameof(ThemeZone.Background)}");
    internal static ColorBinding GroundHalo { get; } = ColorBinding.Ground.With(Alpha(0.7d));
    internal static ColorBinding PanelGround { get; } = PanelBackground;
    public static ColorBinding Ink { get; } = Text(Legible(4.5d));
    internal static ColorBinding PanelInk { get; } = Text(new ColorModifier.Legible(4.5d) { Against = PanelBackground });
    internal static ColorBinding Accent { get; } = Setting(static () => AppearanceSettings.SelectedObjectColor);
    internal static ColorBinding Feedback { get; } = Setting(static () => AppearanceSettings.FeedbackColor, Legible(3d));
    internal static ColorBinding Focus { get; } = Accent.With(Legible(3d));
    internal static ColorBinding Tracking { get; } = Setting(static () => AppearanceSettings.TrackingColor);
    public static ColorBinding Captured { get; } = Setting(static () => SmartTrackSettings.ActivePointColor);
    internal static ColorBinding Falloff { get; } = Setting(static () => SoftTransformSettings.FalloffColor);
    public static ColorBinding Refused { get; } = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 255d, 98d, 66d)).With(Legible(4d));
    internal static ColorBinding Modified { get; } = new ColorBinding.Inherit(new ThemeKey.Paint(PaintColor.ModifiedValueControlColor)) { Modifiers = [Legible(3d)] };

    internal static ColorBinding Setting(System.Linq.Expressions.Expression<Func<System.Drawing.Color>> member, params Seq<ColorModifier> modifiers)
        => new ColorBinding.Inherit(ThemeKey.Of(member)) { Modifiers = modifiers };

    internal static ColorBinding Directed(Option<Axes> axis) => axis.Bind(static held => s_axes.Find(row => row.Axis == held)).Map(static row => row.Color).IfNone(Ink);

    public static Option<WidgetPaint> Tint(ColorBinding paint, double alpha) => Some<WidgetPaint>(paint.With(Alpha(alpha)));

    private static readonly Seq<(Axes Axis, ColorBinding Color)> s_axes = [
        (Axes.X, Setting(static () => GumballSettings.XAxisColor, Legible(3d))),
        (Axes.Y, Setting(static () => GumballSettings.YAxisColor, Legible(3d))),
        (Axes.Z, Setting(static () => GumballSettings.ZAxisColor, Legible(3d))),
    ];

    private static ColorBinding.Inherit Text(ColorModifier legible)
        => new ColorBinding.Inherit(new ThemeKey.Entry($"{nameof(Rhino.UI.ThemeSettings.Content)}.{nameof(ThemeZone.Text)}.{nameof(TextThemeElement.Enabled)}")) { Modifiers = [legible] };

    private static ColorModifier.Legible Legible(double ratio) => new(ratio);

    private static ColorModifier.Adjust Alpha(double alpha) => new() { Alpha = alpha };

    // --- [STATES]

    internal static TimingCurve ValueTransition { get; } = Over(150d);

    private static readonly Option<WidgetPaint> s_dimmed = Toward(ColorBinding.Ground, 0.7d);

    private static readonly WidgetStyle s_states = new() {
        Transition = ValueTransition,
        States = HashMap(
            (WidgetStyleState.Disabled, new WidgetStyle { Fill = s_dimmed, Stroke = s_dimmed, Ink = s_dimmed, Halo = s_dimmed, Opacity = Some<Scalar>(0.48d) }),
            (WidgetStyleState.Faulted, new WidgetStyle { Stroke = Some<WidgetPaint>(Feedback), Dash = DashPattern.Of(3d, 2d), WidthFactor = 1.5d, Transition = Over(80d) })),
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
                Stroke = Some<WidgetPaint>(Focus), Width = Some<Scalar>(1.5d), Inner = Some<Scalar>(2d), Halo = Some<WidgetPaint>(ColorBinding.Ground), Transition = Over(100d),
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
            Ink = Some<WidgetPaint>(Ink), FontSize = Some<Scalar>(size), Fill = Tint(ColorBinding.Ground, 0.80d), Corners = Corners.Round(3f).ThrowIfFail(), Inset = new Vector2d(4.5d, 2d),
            OccludedOpacity = 1d,
        });

    private static TimingCurve.Eased Over(double milliseconds) => new(NodaTime.Duration.FromMilliseconds(milliseconds), Easing.EaseOut);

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
                .Map(static (member, index) => Row(WidgetRole.Handle, Stroked(new ColorBinding.Inherit(new ThemeKey.Widget(member)) { Modifiers = [Legible(3d)] }), (uint)index))
            + s_axes.Map(static (row, index) => Row(WidgetRole.Axis, Stroked(row.Color), (uint)index))
            + Seq(Row(WidgetRole.Marquee, Stroked(Setting(static () => AppearanceSettings.SelectionWindowCrossingStrokeColor)) with {
                Fill = Some<WidgetPaint>(Setting(static () => AppearanceSettings.SelectionWindowCrossingFillColor)),
            }, 1u)))));

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConcurrentDictionary<(WidgetRole Role, Option<uint> Series), WidgetStyle>> s_rows = [];

    private static readonly ConditionalWeakTable<WidgetStyleSheet, ConditionalWeakTable<WidgetStyleSheet, WidgetStyleSheet>> s_combined = [];

    internal WidgetStyle this[WidgetRole role, Option<uint> series] => s_rows.GetOrAdd(this, static _ => []).GetOrAdd(
        (role, series.Filter(held => Styles.ContainsKey((role, Some(held))))), static (key, sheet) => sheet.Styled(key.Role, key.Series), this);

    public WidgetStyle For(WidgetPart part) => this[part.Role, part.Series].Combine(part.Style);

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

    [Description("Handles, lines, ticks, previews, labels and measures in one color, kept readable over the ground of each viewport")]
    public WidgetStyleSheet Tinted(ColorBinding paint)
        => Combine(new WidgetStyleSheet(toHashMap(
            Seq(WidgetRole.Handle, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Tick, WidgetRole.Preview)
                .Map(role => Row(role, Stroked(paint.With(Legible(3d)))))
            + Seq(WidgetRole.TickLabel, WidgetRole.Label, WidgetRole.Measure)
                .Map(role => Row(role, new WidgetStyle { Ink = Some<WidgetPaint>(paint.With(Legible(4.5d))) })))));

    [Description("Labels and measures in one text size in points, with ticks and readouts smaller and larger in proportion")]
    public WidgetStyleSheet Sized(Scalar points)
        => Combine(new WidgetStyleSheet(toHashMap(toSeq(WidgetRole.Items).Choose(role =>
            from size in role.Style.FontSize
            from label in WidgetRole.Label.Style.FontSize
            select Row(role, new WidgetStyle { FontSize = Some(points * size / label) })))));

    private static ((WidgetRole Role, Option<uint> Series) Key, WidgetStyle Style) Row(WidgetRole role, WidgetStyle style, Option<uint> series = default) => ((role, series), style);

    private static WidgetStyle Stroked(ColorBinding paint) => new() { Stroke = Some<WidgetPaint>(paint) };
}
