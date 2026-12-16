using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);

    public Matrix3x2 Shares(PixelExtent extent)
        => Matrix3x2.CreateRotation((float)Rotation.Radians) * Matrix3x2.CreateScale(new Vector2(extent.ShortSide, -extent.ShortSide)) * Matrix3x2.CreateTranslation(extent.Point(Center.Vector))
            * Matrix3x2.CreateScale(new Vector2(1f / extent.Width, 1f / extent.Height));
}

public sealed record Blackbody(UnitsNet.Temperature Cool, UnitsNet.Temperature Hot) {
    private static readonly Func<(Blackbody Body, float Warm, float Radiance, Gamut Gamut), RampTable> s_glow = memo(static ((Blackbody Body, float Warm, float Radiance, Gamut Gamut) key) =>
        RampTable.Glow(key.Body.Cool, key.Body.Hot, key.Warm, key.Radiance, key.Gamut, RampSampling.Endpoint, 257).ThrowIfFail());

    public static Blackbody Default { get; } = new(UnitsNet.Temperature.FromKelvins(800d), UnitsNet.Temperature.FromKelvins(2000d));

    public RampTable Glow(Gamut gamut, float warm = 0.5f, float radiance = 0f) => s_glow((this, warm, radiance, gamut));
}

[SmartEnum<string>]
public sealed partial class ShapeFit {
    public static readonly ShapeFit ShortSide = new("short-side", static _ => Vector2.One);
    public static readonly ShapeFit LongSide = new("long-side", static extent => new Vector2((float)int.Max(extent.Width, extent.Height) / extent.ShortSide));

    [UseDelegateFromConstructor]
    public partial Vector2 Scale(PixelExtent extent);
}

[SmartEnum<string>]
public sealed partial class ShapeKind {
    public static readonly ShapeKind Ellipse = new("ellipse", static (shape, half) => DistanceField.Ellipse.Validated(half, shape.Exponent).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Box = new("box", static Fin<DistanceField> (shape, half) => new DistanceField.Box(half, shape.Roundness));
    public static readonly ShapeKind Polygon = new("polygon", static (shape, half) => DistanceField.Polygon.Validated(half, shape.Sides, shape.Inset, shape.Roundness).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Ring = new("ring", static (shape, half) => DistanceField.Ellipse.Validated(half, shape.Exponent).Map(DistanceField (outline) => new DistanceField.Ring(outline, shape.Inset)));
    public static readonly ShapeKind Cross = new("cross", static Fin<DistanceField> (shape, half) => new DistanceField.Cross(half, shape.Inset, shape.Roundness));
    public static readonly ShapeKind Heart = new("heart", static (_, half) => DistanceField.Heart.Validated(half).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Triangle = new("triangle", static (shape, half) => DistanceField.Triangle.Validated(half, shape.Apex, shape.Roundness).Map(static DistanceField (field) => field));

    [UseDelegateFromConstructor]
    public partial Fin<DistanceField> Field(ShapePrimitive shape, Vector2 half);
}

public sealed record ShapePrimitive(
    ShapeKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, float Roundness, float Exponent, int Sides, float Inset, float Apex, ShapeFit Fit) {
    public static ShapePrimitive Default { get; } =
        new(ShapeKind.Ellipse, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f), 0f, 2f, 5, 0f, 0f, ShapeFit.ShortSide);

    public Fin<DistanceField> Field(PixelExtent extent)
        => Kind.Field(this, new Vector2(Width, Height) * Fit.Scale(extent)).Map(DistanceField (field) => new DistanceField.Placed(
            field, DistanceField.Point(extent, Placement.Center), Placement.Rotation));

    public UnitRect Bounds(PixelExtent extent) {
        (Vector2 center, Vector2 reach) = (Placement.Center.Vector, new Vector2(Width, Height) * Fit.Scale(extent) * extent.ShortSide / new Vector2(extent.Width, extent.Height));
        return new UnitRect(Within(center - reach), Within(center + reach));
    }

    public Fin<ShapePrimitive> Filling(UnitRect area, PixelExtent extent) {
        Vector2 reach = Vector2.Abs(area.High.Vector - area.Low.Vector) * new Vector2(extent.Width, extent.Height) / (2f * Fit.Scale(extent));
        return from width in ShortSideLength.Of(reach.X, extent)
               from height in ShortSideLength.Of(reach.Y, extent)
               select this with { Width = width, Height = height, Placement = Placement with { Center = Within((area.Low.Vector + area.High.Vector) / 2f) } };
    }

    private static UnitPoint Within(Vector2 at) => new(Fraction.Clamped(at.X), Fraction.Clamped(at.Y));
}

public sealed record ShapeStyle(Unicolour Outline, bool Inverted) {
    public static ShapeStyle Default { get; } = new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted: false) { Fill = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d) };

    public Option<Unicolour> Fill { get; init; }
    public Option<ShortSideLength> OutlineWidth { get; init; }
    public Option<ShortSideLength> OutlineOffset { get; init; }
    public Option<ShortSideLength> Feather { get; init; }
    public Option<ShortSideLength> Roughness { get; init; }

    public PixelPass Drawn(DistanceField field, EffectContext context, int seed) {
        Matrix3x2 frame = FieldPlacement.Default.Frame(context.Extent);
        return Drawn(new PixelPass.Generated(context.Extent, new ProceduralField.Distance(field, frame)), frame, context, HashSeed.Of(NoiseSequence.Shapes, seed));
    }

    public PixelPass Drawn(PixelPass distances, Matrix3x2 frame, EffectContext context, HashSeed seed)
        => new PixelPass.Generated(context.Extent, new ProceduralField.ShapeLayer(
            distances, frame, Outline, Fill, context.Encoding, Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide,
            OutlineOffset.Share, OutlineWidth.Share, Roughness.Share, Inverted, seed));
}

public sealed record GradientFill(
    GradientKind Kind,
    FieldPlacement Placement,
    [property: Description("Distance across from the center where the ramp ends, half the span of a linear ramp")] ShortSideLength Width,
    [property: Description("Distance down from the center where a radial or box ramp ends")] ShortSideLength Height,
    ColorRamp Colors) : IEffect<GradientFill>, IDomains<GradientFill> {
    public static Seq<DomainRule<GradientFill>> Domains { get; } = [
        DomainRule.Of(static (GradientFill state) => state.Width, static _ => Scale.Free with { Usual = Some((0.1d, 1.5d)) }),
    ];

    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f), Ramps.Grayscale);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from sized in Fault.Unless(Width > 0f && Height > 0f, ImagingReason.Range, (Width, Height))
           from colors in RampTable.Integral(Colors, context.Working)
           select Some<EffectResult>(new EffectResult.Layer(new PixelPass.Generated(
               context.Extent, new ProceduralField.RampGradient(colors, context.Encoding, Kind, Placement.Frame(context.Extent), new Vector2(Width, Height)))));
}

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(Css.White, Css.Black, Css.White, Css.Black);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(new EffectResult.Layer(new PixelPass.Generated(context.Extent, new ProceduralField.CornerColors(TopLeft, TopRight, BottomRight, BottomLeft, context.Encoding))));
}

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes>, IDomains<Stripes> {
    public static Seq<DomainRule<Stripes>> Domains { get; } = [
        DomainRule.Of(static (Stripes state) => state.Wavelength, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
    ];

    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, Ramps.Grayscale);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from span in Fault.Unless(Wavelength > 0f, ImagingReason.Range, Wavelength)
           from colors in RampTable.Levels(Colors, context.Working)
           let time = Clock.At(context).TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           select Some<EffectResult>(new EffectResult.Layer(new PixelPass.Generated(context.Extent, new ProceduralField.Stripes(
               colors, context.Encoding, Profile, Placement.Frame(context.Extent), Bend, Wavelength, (float)(start - double.Floor(start))))));
}

public sealed record Grid(
    GridPattern Pattern,
    FieldPlacement Placement,
    [property: Description("Height of a row of cells")] ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    [property: Description("Color of alternate checks, which each brick blends toward by a seeded draw")] Unicolour AlternateColor,
    int Seed = 0) : IEffect<Grid>, IDomains<Grid> {
    public static Seq<DomainRule<Grid>> Domains { get; } = [
        DomainRule.Of(static (Grid state) => state.Cell, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
    ];

    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 3f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d)) {
        LineWidth = ShortSideLength.Create(0.00522667f),
    };

    public Option<ShortSideLength> LineWidth { get; init; }

    [Description("Width over which lines and cell edges soften, one pixel when none")]
    public Option<ShortSideLength> Feather { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        return new BrickPattern(
                Cell, Cell * (float)Aspect, Offset, 2, 1f, 0, LineWidth.Share, Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
            .Fitted(frame, context.Extent)
            .Map(lattice => Some<EffectResult>(new EffectResult.Layer(new PixelPass.Generated(context.Extent, new ProceduralField.Grid(
                Pattern, lattice, frame, LineColor, CellColor, AlternateColor, context.Encoding, HashSeed.Of(NoiseSequence.Grid, Seed))))));
    }
}

[SmartEnum<string>]
public sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new("union", static (first, second, smoothing) => new DistanceField.Union(first, second, smoothing));
    public static readonly ShapeOperation Difference = new("difference", static (first, second, smoothing) => new DistanceField.Difference(first, second, smoothing));
    public static readonly ShapeOperation Intersection = new("intersection", static (first, second, smoothing) => new DistanceField.Intersection(first, second, smoothing));

    [UseDelegateFromConstructor]
    public partial DistanceField Join(DistanceField first, DistanceField second, float smoothing);
}

public closed record ShapeJoin {
    public sealed record Combined : ShapeJoin {
        public ShapeOperation Operation { get; init; } = ShapeOperation.Union;
        [Description("Width over which the two shapes blend where they meet")]
        public Option<ShortSideLength> Smoothing { get; init; }
    }

    public sealed record Morphed([property: Description("0 draws the first shape, 1 the second")] float Progress = 0f) : ShapeJoin;

    public DistanceField Joined(DistanceField first, DistanceField second)
        => this switch {
            Combined { Operation: var operation, Smoothing: var smoothing } => operation.Join(first, second, smoothing.Share),
            Morphed { Progress: var progress } => new DistanceField.Morph(first, second, progress),
        };
}

public sealed record Shapes(ShapePrimitive First, ShapePrimitive Second, ShapeStyle Style, int Seed = 0) : IEffect<Shapes>, IDomains<Shapes> {
    public static Seq<DomainRule<Shapes>> Domains { get; } = [
        DomainRule.Of(static (Shapes state) => state.First.Width, static _ => Scale.Free with { Usual = Some((0.05d, 1d)) }),
    ];

    public static Shapes Default { get; } = new(ShapePrimitive.Default, ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = 0.3f }, ShapeStyle.Default);

    public Option<ShapeJoin> Join { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from first in First.Field(context.Extent)
           from field in Join.Map(shape => Second.Field(context.Extent).Map(second => shape.Joined(first, second))).IfNone(first)
           select Some<EffectResult>(new EffectResult.Layer(Style.Drawn(field, context, Seed)));
}

public sealed record Letterbox(ShapeStyle Style, int Seed = 0) : IEffect<Letterbox> {
    public static Letterbox Default { get; } =
        new(ShapeStyle.Default with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted = true }) { Aspect = Factor.Clamped(2.39f) };

    public static Letterbox FilmGate { get; } = Default with {
        Aspect = None,
        Inset = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Radius = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Style = Default.Style with {
            Feather = ShortSideLength.Create(PixelExtent.Reference.Share(10d / 3d * double.Sqrt(double.Tau))),
            Roughness = ShortSideLength.Create(PixelExtent.Reference.Share(6d)),
        },
    };

    [Description("Width over height of the window, the frame's own when none")]
    public Option<Factor> Aspect { get; init; }

    [Description("Margin between the frame's edges and the window")]
    public Option<ShortSideLength> Inset { get; init; }

    [Description("Corner radius of the window, up to its shorter half")]
    public Option<ShortSideLength> Radius { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Vector2 frame = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide;
        return Some<EffectResult>(new EffectResult.Layer(Style.Drawn(
            (Aspect.Map(static aspect => (float)aspect).Map(aspect => Vector2.Min(frame, new Vector2(frame.Y * aspect, frame.X / aspect))).IfNone(frame) / 2f - new Vector2(Inset.Share)) switch {
                var half when Vector2.GreaterThanAll(half, Vector2.Zero) => new DistanceField.Box(half, float.Min(Radius.Share / float.Min(half.X, half.Y), 1f)),
                _ => new DistanceField.Empty(),
            },
            context,
            Seed)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Ramps {
    public static ColorRamp White { get; } = Solid(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d));

    public static ColorRamp Grayscale { get; } =
        Linear(new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d)), Fraction.MinValue), new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d)), Fraction.MaxValue));

    public static ColorRamp Solid(Unicolour color) => Linear(new Stop(new ColorValue.Fixed(color), Fraction.MinValue));

    public static ColorRamp Threshold(Unicolour color, Fraction low, Fraction high, bool eased = false)
        => Linear(new Stop(new ColorValue.Fixed(color) { Alpha = Fraction.MinValue }, low), new Stop(new ColorValue.Fixed(color), high)) with { Easing = eased ? Easing.Smoothstep : Easing.Linear };

    public static ColorRamp Sampled(Func<Fraction, Unicolour> color, params ReadOnlySpan<float> at)
        => Linear([.. at.ToArray().Select(Fraction.Clamped).Select(position => new Stop(new ColorValue.Fixed(color(position)), position))]);

    public static float Share(float value, float low, float high) => float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<Stop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
