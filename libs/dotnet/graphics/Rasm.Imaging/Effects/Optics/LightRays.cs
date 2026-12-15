using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LightRays(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 1f, [property: Range(0d, double.PositiveInfinity)] float Softness = 0.1f,
    float Jitter = 0f, int Seed = 0) : IEffect<LightRays> {
    public static LightRays Default { get; } = new();

    public FlareSource Source { get; init; } = FlareSource.Default;
    public ShortSideLength Size { get; init; } = ShortSideLength.Of(0.5d * double.Hypot(PixelExtent.Reference.Width, PixelExtent.Reference.Height), PixelExtent.Reference);
    public Unicolour Tint { get; init; } = new(ColourSpace.Rgb, 1d);
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Source.Needs + Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Source.Located(context).Bind(located => located
            .Map(source => (source.Anchor, Rays: new PixelPass.Generated(context.Extent, new ProceduralField.Rays(
                source.Anchor, new PixelPass.Positional(input, new PositionalOperation.BrightPass(Threshold, Softness)), source.Depth, Tint, context.Encoding,
                float.Truncate((float)Size.Pixels(context.Extent)), Jitter, float.Exp2(Layer.Exposure),
                HashSeed.Of(NoiseStream.LightRays, Seed, BitConverter.SingleToUInt32Bits((float)Clock.At(context).TotalSeconds))))))
            .Traverse(shaft => Glare.Spread(input, Threshold, Softness, _ => shaft.Rays, Layer.Mode, 1f, shaft.Anchor switch {
                LightAnchor.Screen => Seq<Mask>(),
                LightAnchor.Projected => Seq(new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some<PixelPass>(shaft.Rays), Inverted: false)),
            }))
            .As()
            .Map(static staged => staged.Flatten()));
}
