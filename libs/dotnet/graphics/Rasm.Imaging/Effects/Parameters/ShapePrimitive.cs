using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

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
            field, (extent.Point(Placement.Center.Vector) - extent.Point(FieldPlacement.Default.Center.Vector)) * new Vector2(1f, -1f) / extent.ShortSide, Placement.Rotation));
}

public sealed record ShapeStyle(Unicolour Outline, bool Inverted) {
    public static ShapeStyle Default { get; } = new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted: false) { Fill = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d) };

    public Option<Unicolour> Fill { get; init; }
    public Option<ShortSideLength> OutlineWidth { get; init; }
    public Option<ShortSideLength> OutlineOffset { get; init; }
    public Option<ShortSideLength> Feather { get; init; }
    public Option<ShortSideLength> Roughness { get; init; }

    public PixelPass Layer(DistanceField field, EffectContext context, int seed) {
        Matrix3x2 frame = FieldPlacement.Default.Frame(context.Extent);
        return Layer(new PixelPass.Generated(context.Extent, new ProceduralField.Distance(field, frame)), frame, context, HashSeed.Of(NoiseStream.Shapes, seed));
    }

    public PixelPass Layer(PixelPass distances, Matrix3x2 frame, EffectContext context, HashSeed seed)
        => new PixelPass.Generated(context.Extent, new ProceduralField.ShapeLayer(
            distances, frame, Outline, Fill, context.Encoding, Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide,
            OutlineOffset.Share, OutlineWidth.Share, Roughness.Share, Inverted, seed));
}
