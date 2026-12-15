using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public closed record LensDirt {
    public sealed record Specks(float Coverage = 0.2f, int Seed = 0) : LensDirt {
        public ShortSideLength Scale { get; init; } = ShortSideLength.Across(0.05f, PixelExtent.Reference);
    }

    public PixelPass Soil(PixelExtent extent)
        => this switch {
            Specks { Coverage: var coverage, Scale: var scale, Seed: var seed } => new PixelPass.Generated(
                extent, new ProceduralField.Spectral(2d, scale.Pixels(extent), coverage, HashSeed.Of(NoiseStream.StarGlare, seed))),
        };
}

public sealed record Bloom([property: Range(0d, double.PositiveInfinity)] float DirtGain = 1f) : IEffect<Bloom> {
    public static Bloom Default { get; } = new();

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(0.5f);
    [Range(0d, 1d)] public float Strength { get; init; } = 0.7f * float.Pow(0.15f, 1.5f);
    public Option<LensDirt> Dirt { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Strength switch {
            0f => Option<PixelPass>.None,
            _ => Glare.Spread(input, 0f, 0f,
                light => Dirt.Fold<PixelPass>(
                    new PixelPass.Filtered(light, new ImageFilter.Bloom((int)float.Log2(float.Max(1f, (float)Size.Pixels(context.Extent))) - 1)),
                    (bloomed, dirt) => Glare.Dirt(bloomed, dirt.Soil(context.Extent), DirtGain)),
                BlendingMode.Normal, Strength, []),
        };
}
