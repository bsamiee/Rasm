using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Halftone(
    SpotFunction Shape, ShortSideLength Size, Separation Separation, HalftoneScreen Cyan, HalftoneScreen Magenta, HalftoneScreen Yellow, HalftoneScreen Key, float CrossOnset,
    Unicolour KeyColor, Option<Unicolour> Paper, BlendingMode Mode) : IEffect<Halftone> {
    public static Halftone Default { get; } = new(
        SpotFunction.Round, ShortSideLength.Of(120d, PixelExtent.Reference), Separation.Mono, HalftoneScreen.Cyan, HalftoneScreen.Magenta, HalftoneScreen.Yellow, HalftoneScreen.Key, 1f,
        new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), BlendingMode.Normal);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Mode.Mixed(input, new PixelPass.Generated(context.Extent, new ProceduralField.Halftone(
            input, Cyan, Magenta, Yellow, Key, Size.Pixels(context.Extent), CrossOnset, Shape, Separation, KeyColor, Paper, context.Encoding)), 1f, []);
}
