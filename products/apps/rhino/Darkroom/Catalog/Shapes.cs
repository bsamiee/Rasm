using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal;
using Rasm.Metal.Encoding;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class ShapeFit {
    public static readonly ShapeFit ShortSide = new("short-side", static _ => Vector2.One);
    public static readonly ShapeFit LongSide = new("long-side", static extent => new Vector2((float)int.Max(extent.Width, extent.Height) / extent.ShortSide));

    [UseDelegateFromConstructor]
    public partial Vector2 Scale(PixelExtent extent);
}

[SmartEnum<string>]
internal sealed partial class ShapeKind {
    public static readonly ShapeKind Ellipse = new("ellipse", static (shape, half) => DistanceField.Ellipse.Validated(half, shape.Exponent).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Box = new("box", static Fin<DistanceField> (shape, half) => new DistanceField.Box(half, shape.Roundness));
    public static readonly ShapeKind Polygon = new("polygon", static (shape, half) => DistanceField.Polygon.Validated(half, shape.Sides, shape.Inset, shape.Roundness).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Ring = new("ring", static (shape, half) => DistanceField.Ring.Validated(half, shape.Exponent, shape.Inset).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Cross = new("cross", static Fin<DistanceField> (shape, half) => new DistanceField.Cross(half, shape.Inset, shape.Roundness));
    public static readonly ShapeKind Heart = new("heart", static (_, half) => DistanceField.Heart.Validated(half).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Triangle = new("triangle", static (shape, half) => DistanceField.Triangle.Validated(half, shape.Apex, shape.Roundness).Map(static DistanceField (field) => field));

    [UseDelegateFromConstructor]
    public partial Fin<DistanceField> Field(ShapePrimitive shape, Vector2 half);
}

[SmartEnum<string>]
internal sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new("union", static (first, second, smoothing, _) => new DistanceField.Union(first, second, smoothing));
    public static readonly ShapeOperation Difference = new("difference", static (first, second, smoothing, _) => new DistanceField.Difference(first, second, smoothing));
    public static readonly ShapeOperation Intersection = new("intersection", static (first, second, smoothing, _) => new DistanceField.Intersection(first, second, smoothing));
    public static readonly ShapeOperation Morph = new("morph", static (first, second, _, progress) => new DistanceField.Morph(first, second, progress));

    [UseDelegateFromConstructor]
    public partial DistanceField Join(DistanceField first, DistanceField second, float smoothing, float progress);
}

internal sealed record ShapePrimitive(ShapeKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, float Roundness, float Exponent, int Sides, float Inset, float Apex, ShapeFit Fit) {
    public static ShapePrimitive Default { get; } = new(ShapeKind.Ellipse, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f), 0f, 2f, 5, 0f, 0f, ShapeFit.ShortSide);

    public Fin<DistanceField> Field(PixelExtent extent) =>
        Kind.Field(this, new Vector2(Width, Height) * Fit.Scale(extent)).Map(DistanceField (field) => new DistanceField.Placed(
            field, (extent.Point(Placement.Center) - extent.Point(FieldPlacement.Default.Center)) * new Vector2(1f, -1f) / extent.ShortSide, Placement.Rotation));
}

internal sealed record ShapeStyle(Unicolour Outline, bool Inverted) {
    private static readonly NoiseSourceTerms Gate = (NoiseBasis.Perlin.Default with {
        Dimensions = NoiseDimensions.Four,
        Octaves = Octaves.Create(15f, 0.9f, 2f),
        Distortion = 1.9f,
        Fractal = Fractal.RidgedMultifractal,
        Gain = 74.5f,
    }).Terms;

    public Option<Unicolour> Fill { get; init; }
    public Option<ShortSideLength> OutlineWidth { get; init; }
    public Option<ShortSideLength> OutlineOffset { get; init; }
    public Option<ShortSideLength> Feather { get; init; }
    public Option<ShortSideLength> Roughness { get; init; }

    public static ShapeStyle Default { get; } = new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted: false) { Fill = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d) };

    public Fin<PixelPass> Layer(DistanceField field, PassContext context, int seed) =>
        FieldPlacement.Default.Frame(context.Extent) switch {
            var frame => Layer(new PixelPass.Generated(context.Extent, new ProceduralField.Distance(field, frame)), frame, context, new HashSeed(seed, 0u, Shapes.Stream)),
        };

    public Fin<PixelPass> Layer(PixelPass distances, Matrix3x2 frame, PassContext context, HashSeed seed) =>
        RampLight.Table(RampLight.Lights(Outline.Cons(Fill.ToSeq()), context.Working), context).Map(PixelPass (colors) => new PixelPass.Kernel(
            new PixelKernel<ShapeLayer>(new ShapeLayer {
                Frame = frame, Gate = Gate, Seed = seed.Terms, Band = Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide,
                OutlineOffset = OutlineOffset.Share, OutlineWidth = OutlineWidth.Share, Roughness = Roughness.Share, Inverted = Inverted.Flag,
            }),
            [distances, colors], context.Extent));
}

internal sealed record Shapes(ShapePrimitive First, ShapePrimitive Second, float Progress, ShapeStyle Style, GeneratedLayer Layer, int Seed) : IPixelStage<Shapes> {
    public const uint Stream = 16u;

    public Option<ShapeOperation> Operation { get; init; }
    public Option<ShortSideLength> Smoothing { get; init; }

    public static Shapes Default { get; } = new(
        ShapePrimitive.Default, ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = 0.3f }, 0f, ShapeStyle.Default, GeneratedLayer.Default, 0);

    public static Fin<Option<PixelPass>> Pass(Shapes state, PixelPass input, PassContext context) =>
        from first in state.First.Field(context.Extent)
        from field in state.Operation.Match<Fin<DistanceField>>(
            Some: operation => state.Second.Field(context.Extent).Map(second => operation.Join(first, second, state.Smoothing.Share, state.Progress)),
            None: () => first)
        from layer in state.Style.Layer(field, context, state.Seed)
        select Some(state.Layer.Over(input, layer));
}

internal sealed record Lightning(
    FieldPlacement Placement, ShortSideLength Length, ShortSideLength Thickness, int Depth, float Displacement, int Branches, float Reach, Angle Spread, float Taper, float Speed,
    ShapeStyle Style, GeneratedLayer Layer, int Seed, Timing Timing, Hold Hold) : IPixelStage<Lightning> {
    private const uint Stream = 17u;

    public static Lightning Default { get; } = new(
        FieldPlacement.Default, ShortSideLength.Create(1f / 2f), ShortSideLength.Create(0.01f / (5f - (4.5f * 0.5f)) * ReferenceFrame.GreaterSide), (int)BoltLimit.Levels, 0.5f, 3, 0.4f,
        Angle.FromRadians(0.5d), 0.5f, 1f / 0.05f, ShapeStyle.Default, GeneratedLayer.Added with { Exposure = 3f }, 0, Timing.Default, Hold.Create(Duration.FromMilliseconds(50)));

    public static Fin<Option<PixelPass>> Pass(Lightning state, PixelPass input, PassContext context) =>
        from vertices in PixelExtent.Validated((1 << (int)BoltLimit.Levels) + 1, 1 + state.Branches)
        let seed = new HashSeed(state.Seed, 0u, Stream)
        let frame = state.Placement.Frame(context.Extent)
        let path = new PixelPass.Kernel(
            new PixelKernel<BoltPath>(new BoltPath {
                Length = state.Length, Thickness = state.Thickness, Displacement = state.Displacement, Reach = state.Reach, Spread = (float)state.Spread.Radians, Taper = state.Taper,
                Clock = 2f * state.Speed * (float)state.Hold.Held(state.Timing.At(context)).TotalSeconds, Depth = state.Depth, Seed = seed.Terms,
            }),
            [], vertices)
        from layer in state.Style.Layer(new PixelPass.Kernel(new PixelKernel<BoltField>(new BoltField { Frame = frame }), [path], context.Extent), frame, context, seed)
        select Some(state.Layer.Over(input, layer));
}

internal sealed record Letterbox(ShapeStyle Style, GeneratedLayer Layer, int Seed) : IPixelStage<Letterbox> {
    public Option<float> Aspect { get; init; }
    public Option<ShortSideLength> Inset { get; init; }
    public Option<ShortSideLength> Radius { get; init; }

    public static Letterbox Default { get; } = new(ShapeStyle.Default with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted = true }, GeneratedLayer.Default, 0) { Aspect = 2.39f };

    public static Letterbox FilmGate { get; } = Default with {
        Aspect = None,
        Inset = ShortSideLength.Create(40f / ReferenceFrame.Height),
        Radius = ShortSideLength.Create(40f / ReferenceFrame.Height),
        Style = Default.Style with { Feather = ShortSideLength.Create(10f / 3f * float.Sqrt(float.Tau) / ReferenceFrame.Height), Roughness = ShortSideLength.Create(6f / ReferenceFrame.Height) },
    };

    public static Seq<(string Name, Func<Letterbox, Letterbox> Look)> Looks { get; } = [(nameof(FilmGate), static _ => FilmGate)];

    public static Fin<Option<PixelPass>> Pass(Letterbox state, PixelPass input, PassContext context) {
        Vector2 frame = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide;
        Vector2 half = (state.Aspect.Map(aspect => aspect >= frame.X / frame.Y ? new Vector2(frame.X, frame.X / aspect) : new Vector2(frame.Y * aspect, frame.Y)).IfNone(frame) / 2f)
            - new Vector2(state.Inset.Share);
        float small = float.Min(half.X, half.Y);
        DistanceField window = small <= 0f ? new DistanceField.Empty() : new DistanceField.Box(half, float.Min(state.Radius.Share, small) / small);
        return state.Style.Layer(window, context, state.Seed).Map(layer => Some(state.Layer.Over(input, layer)));
    }
}
