using System.ComponentModel;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Halftone(
    SpotFunction Shape,
    [property: Description("Distance between neighboring dots of each screen")] ShortSideLength Size,
    [property: Description("Mono prints luminance on the key plate alone, process splits color over four inks")] Separation Separation,
    HalftoneScreen Cyan,
    HalftoneScreen Magenta,
    HalftoneScreen Yellow,
    HalftoneScreen Key,
    [property: Description("Ink level past which each plate adds dots crossed at a right angle, 1 for none")] float CrossOnset,
    [property: Description("Color the key plate prints")] Unicolour KeyColor,
    [property: Description("Color under the inks, and none prints over the picture")] Option<Unicolour> Paper,
    BlendingMode Mode) : IEffect<Halftone> {
    public static Halftone Default { get; } = new(
        SpotFunction.Round, ShortSideLength.Of(120d, PixelExtent.Reference), Separation.Mono, HalftoneScreen.Cyan, HalftoneScreen.Magenta, HalftoneScreen.Yellow, HalftoneScreen.Key, 1f,
        Css.Black, Css.White, BlendingMode.Normal);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Mode.Mixed(input, new PixelPass.Generated(context.Extent, new ProceduralField.Halftone(
            input, Cyan, Magenta, Yellow, Key, Size.Pixels(context.Extent), CrossOnset, Shape, Separation, KeyColor, Paper, context.Encoding)), 1f, []);
}
