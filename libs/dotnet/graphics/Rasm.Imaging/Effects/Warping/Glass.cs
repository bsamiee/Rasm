using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Glass(float Strength = 0f, int Seed = 0) : IEffect<Glass> {
    public GlassSurface Texture { get; init; } = new GlassSurface.Raindrops(0.5f, 0.5f, 0.5f, 0.05f, 2f, 0.3f, Angle.FromDegrees(-90), 0f);
    public ShortSideLength Scale { get; init; } = ShortSideLength.Of(960d / 3.8d, PixelExtent.Reference);
    public ShortSideLength Smoothness { get; init; } = ShortSideLength.Of(3d, PixelExtent.Reference);
    public Option<ShortSideLength> Blur { get; init; } = Some(ShortSideLength.Of(14.6d, PixelExtent.Reference));
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Glass Default { get; } = new();

    public EffectNeeds Needs
        => this switch {
            { Texture: GlassSurface.Raindrops { Fall: not 0f } } => Clock.Needs,
            _ => EffectNeeds.None,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch { { Texture: GlassSurface.Raindrops { Density: 0f } } or { Texture: not GlassSurface.Raindrops, Strength: 0f, Blur.IsNone: true } => Option<PixelPass>.None,
            _ => Some(Texture.Pass(
                input, context.Extent, Scale, Strength, Smoothness, Blur, (float)Hold.Held(Clock.At(context)).TotalSeconds, HashSeed.Of(NoiseStream.Glass, Seed),
                Resampling.Sampling, Resampling.Wrap)),
        };
}
