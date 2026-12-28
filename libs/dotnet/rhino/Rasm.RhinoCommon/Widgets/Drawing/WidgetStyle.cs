using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rasm.Unicode;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal double At(WidgetPart part, ScalarScope scope)
        => Lowered switch {
            rhino_reveal.always => 1d,
            rhino_reveal.engaged => EngagedAt(part, scope) ? 1d : 0d,
            rhino_reveal.held => scope.In(part, WidgetStyleState.Pressed) ? 1d : 0d,
            rhino_reveal.near when EngagedAt(part, scope) => 1d,
            rhino_reveal.near => scope.Proximity(part) switch {
                var distance when distance >= Approach.T1 => 0d,
                var distance when distance <= Approach.T0 => 1d,
                var distance => Conversions.Present(Approach.NormalizedParameterAt(distance)).Map(static share => 1d - share).IfNone(0d),
            },
        };

    private static bool EngagedAt(WidgetPart part, ScalarScope scope)
        => scope.In(part, WidgetStyleState.Pressed) || scope.In(part, WidgetStyleState.Hover) || scope.In(part, WidgetStyleState.Focused);
}

[Description("Color of a line, a fill or letters. It follows the theme and the ground of each viewport, or numbers of the state")]
public closed record WidgetPaint {
    internal sealed record Fixed(ColorBinding Color) : WidgetPaint;

    internal sealed record Hsv(Scalar Hue, Scalar Saturation, Scalar Value, Scalar Alpha) : WidgetPaint {
        internal Unicolour ColorAt(ScalarScope scope) => new(ColourSpace.Hsb, double.RadiansToDegrees(Hue.Value(scope)),
            Saturation.Value(scope), Value.Value(scope), Alpha.Value(scope));
    }

    internal sealed record Ramp(Scalar At, Seq<GradientStop> Stops) : WidgetPaint {
        internal Option<Unicolour> ColorAt(ScalarScope scope, Func<ColorBinding, Fin<Unicolour>> resolve) {
            double at = At.Value(scope);
            Seq<(GradientStop Stop, double At)> stops = GradientStop.Arranged(Stops, scope);
            return stops.Head.Bind(first => at <= first.At ? first.Stop.ColorAt(scope, resolve)
                : stops.Zip(stops.Tail).Find(pair => pair.Second.At >= at).Match(
                    Some: pair => from low in pair.First.Stop.ColorAt(scope, resolve)
                                  from high in pair.Second.Stop.ColorAt(scope, resolve)
                                  let progress = pair.Second.At > pair.First.At ? (at - pair.First.At) / (pair.Second.At - pair.First.At) : 1d
                                  select low.Mix(high, ColourSpace.Rgb, progress, premultiplyAlpha: false),
                    None: () => stops.Last.Bind(last => last.Stop.ColorAt(scope, resolve))));
        }
    }

    internal sealed record Shifted(params Seq<ColorModifier> By) : WidgetPaint;

    // --- [CONSTRUCTION]

    public static WidgetPaint Transparent { get; } = new Hsv(0d, 0d, 0d, 0d);

    public static implicit operator WidgetPaint(ColorBinding color) => new Fixed(color);

    public static implicit operator WidgetPaint(Unicolour color) => new Fixed(new ColorBinding.Set(color));

    public static WidgetPaint Of(Bound<Unicolour> color) => Of(color.Number(0), color.Number(1), color.Number(2), color.Number(3));

    [Description("Hue in radians, and saturation, value and alpha from 0 to 1. The color stays as given over every ground and at raised contrast, as a shade over a picture")]
    public static WidgetPaint Of(Scalar hue, Scalar saturation, Scalar value, Scalar alpha) => new Hsv(hue, saturation, value, alpha);

    [Description("The color a place along the stops has, as to pass from one color to another with a number")]
    public static WidgetPaint Between(Scalar at, params Seq<GradientStop> stops) => new Ramp(at, stops);

    [Description("In a state of a style, the color the part has at rest, changed")]
    public static WidgetPaint AtRest(params Seq<ColorModifier> changes) => new Shifted(changes);

    // --- [MODIFIERS]

    internal Option<Unicolour> Sampled(ScalarScope scope, Func<ColorBinding, Fin<Unicolour>> resolve, Option<WidgetPaint> beneath = default)
        => this switch {
            Fixed { Color: var color } => resolve(color).ToOption(),
            Hsv hsv => Some(hsv.ColorAt(scope)),
            Ramp ramp => ramp.ColorAt(scope, resolve),
            Shifted { By: var by } => beneath.Bind(paint => paint.Sampled(scope, resolve))
                .Bind(color => resolve(new ColorBinding.Set(color) { Modifiers = by }).ToOption()),
        };

    internal Fin<WidgetPaint> Modified(ColorModifier modifier)
        => (this, modifier) switch {
            (Fixed { Color: var color }, _) => new Fixed(color.With(modifier)),
            (Hsv painted, ColorModifier.Mix { Toward: var toward, Amount: var amount }) => new Ramp(amount, [new GradientStop(0d, painted), new GradientStop(1d, toward)]),
            (Hsv painted, _) => Fault.Of(RhinoReason.Unsupported, (painted, modifier)),
            (Ramp painted, _) => painted.Stops
                .Traverse(stop => stop.Color.Modified(modifier).Map(color => stop with { Color = color })).As()
                .Map(stops => (WidgetPaint)(painted with { Stops = stops })),
            (Shifted { By: var by }, _) => new Shifted(by.Add(modifier)),
        };
}

[Description("A color at a place of a gradient, itself no gradient and no change of another color")]
public sealed record GradientStop(Scalar Position, WidgetPaint Color) {
    internal Option<Unicolour> ColorAt(ScalarScope scope, Func<ColorBinding, Fin<Unicolour>> resolve) => Color.Sampled(scope, resolve);

    internal static Seq<(GradientStop Stop, double At)> Arranged(Seq<GradientStop> stops, ScalarScope scope)
        => toSeq(stops.AsEnumerable().Select(stop => (Stop: stop, At: stop.Position.Value(scope)))
            .Where(static stop => Rhino.RhinoMath.IsValidDouble(stop.At)).OrderBy(static stop => stop.At)).Strict();
}

public sealed record Gradient(ScalarPoint From, ScalarPoint To, GradientType Type, Seq<GradientStop> Stops) {
    [Description("Times the stops repeat between the two points, mirrored above 1 and in the same direction below -1")]
    public Scalar Repeat { get; init; } = 1d;
}

[Description("Shadow under a plate, its offset and blur in points")]
public sealed record WidgetShadow(Vector2d Offset, double Blur, double Alpha) {
    public Option<ColorBinding> Color { get; init; }

    [Description("What a plate covers with its shadow, in points of the screen with y down")]
    public SKRect Around(SKRect plate) {
        SKRect cast = SKRect.Inflate(plate, (float)Blur, (float)Blur);
        cast.Offset((float)Offset.X, (float)-Offset.Y);
        return SKRect.Union(plate, cast);
    }
}

[SmartEnum]
public sealed partial class WidgetDepth {
    public static readonly WidgetDepth Visible = new(rhino_style_flags.visible);
    public static readonly WidgetDepth XRay = new(rhino_style_flags.xray);
    public static readonly WidgetDepth Overlay = new(rhino_style_flags.overlay);

    internal rhino_style_flags Lowered { get; }
}

public sealed record DashPattern {
    private DashPattern(Seq<double> lengths) => Lengths = lengths;

    public static DashPattern Solid { get; } = new([]);

    public Seq<double> Lengths { get; }

    public Seq<double> Cycle => int.IsEvenInteger(Lengths.Count) ? Lengths : Lengths + Lengths;

    public static DashPattern Of(double on, double off) => (on, off) is (0d, 0d) ? Solid : Validated(on, off).ThrowIfFail();

    public static Fin<DashPattern> Validated(params Seq<double> lengths) {
        Seq<double> pattern = lengths.Strict();
        DashPattern dash = new(pattern);
        return pattern.IsEmpty ? Solid
            : Fault.Unless(pattern.ForAll(static length => length is >= 0d and < double.PositiveInfinity)
                    && Enumerable.Sum(dash.Cycle) is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, pattern)
                .Map(_ => dash);
    }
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
    public Option<DashPattern> OccludedDash { get; init; }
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
    public Option<DashPattern> Dash { get; init; }
    public Option<Scalar> Extent { get; init; }
    public Option<Scalar> Inner { get; init; }
    public Option<Corners> Corners { get; init; }
    public Option<double> PickboxRadius { get; init; }
    public Option<Vector2d> Inset { get; init; }
    public Option<double> Gap { get; init; }
    public Option<PointStyle> Point { get; init; }
    public Option<float> PointRotation { get; init; }

    public WidgetStyle Stroked(WidgetPaint paint, Scalar width) => this with { Stroke = Some(paint), Width = Some(width) };

    public WidgetStyle Faded(Scalar opacity) => this with { Opacity = Some(opacity) };

    // --- [TEXT]

    public Option<string> Face { get; init; }
    public Option<Scalar> FontSize { get; init; }
    public Option<Font.FontWeight> Weight { get; init; }
    public Option<Font.FontStyle> Slant { get; init; }
    public Option<Font.FontStretch> Stretch { get; init; }
    public Option<double> Tracking { get; init; }
    public Option<bool> Uppercase { get; init; }

    internal static string DefaultFace(Option<SolvedTheme> theme)
        => theme.Bind(static held => held.Host.TextStyle.Family).IfNone(static () => AppearanceSettings.DefaultFontFaceName);

    internal TextStyle Typeface(string family)
        => new() {
            Family = Face.IfNone(family),
            Weight = Weight.Map(FaceWeight),
            Width = Stretch.Filter(static stretch => stretch is not Font.FontStretch.Unset).Map(static stretch => (SKFontStyleWidth)(int)stretch),
            Italic = Slant.Filter(static slant => slant is not Font.FontStyle.Unset).Map(static slant => slant is not Font.FontStyle.Upright),
            LetterSpacing = Tracking.Map(static spacing => (float)spacing),
            Case = Uppercase.Map(static upper => upper ? TextCase.Upper : TextCase.Written),
        };

    internal static int FaceWeight(Font.FontWeight weight)
        => weight is Font.FontWeight.Unset ? (int)SKFontStyleWeight.Normal : 100 * (int)weight;

    // --- [STATES]

    public Option<TimingCurve> Transition { get; init; }
    public Option<TimingCurve> Leave { get; init; }
    public HashMap<WidgetStyleState, WidgetStyle> States { get; init; }

    // --- [RESOLUTION]

    public static WidgetStyle Empty { get; } = new();

    internal WidgetStyle ForState(Option<WidgetStyleState> state) => state.Bind(States.Find).Map(Combine).IfNone(this);

    internal double Revealed(WidgetPart part, ScalarScope scope) => Reveal.Map(reveal => reveal.At(part, scope)).IfNone(1d);

    internal WidgetAppearance Painted(ScalarScope scope, Func<ColorBinding, Fin<Unicolour>> resolve, double scale, Option<WidgetStyle> idle = default, double presence = 1d)
        => new(this, scope, resolve, scale, idle, presence);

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
