using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Starfield(
    float StarExposure = 0f, float Twinkle = 0f, float TwinkleRate = 0f, float NebulaDensity = 0.5f, float NebulaExposure = 0f,
    int Seed = 0) : IEffect<Starfield> {
    public static Starfield Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public NoiseBasis Stars { get; init; } = new NoiseBasis.Voronoi(VoronoiNoise.Create(NoiseDimensions.Three, Octaves.Create(2.56f, 0.165441f, 2.6f), VoronoiFeature.F1, 0.4f, 1f, 1f));
    public ShortSideLength StarScale { get; init; } = ShortSideLength.Create(0.1f);
    public ShortSideLength StarRadius { get; init; } = ShortSideLength.Create(0.1f);
    public ColorRamp StarColors { get; init; } = Ramps.Grayscale;
    public ColorRamp NebulaColors { get; init; } = Ramps.Grayscale;
    public NoiseSource Nebula { get; init; } =
        NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(6f, 0.56f, 2f), 0.1f, Fractal.Fbm, 0f, 1f)) };
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (RampTable.Of(StarColors, context.Working, RampSampling.Endpoint), RampTable.Of(NebulaColors, context.Working, RampSampling.Endpoint))
            .Apply((stars, clouds) => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Starfield(
                Stars, stars, StarScale, StarRadius, StarExposure, Twinkle, TwinkleRate, Nebula, clouds, NebulaDensity, NebulaExposure, context.Encoding,
                Clock.At(context).TotalSeconds, Placement.Frame(context.Extent), HashSeed.Of(NoiseStream.Starfield, Seed))))))
            .As();
}
