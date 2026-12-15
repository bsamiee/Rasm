using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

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
