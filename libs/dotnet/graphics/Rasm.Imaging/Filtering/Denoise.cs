using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DenoiseQuality {
    Default = 0,
    Fast = 4,
    Balanced = 5,
    High = 6,
}

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DenoiseFilter {
    public sealed record Beauty(Option<DenoiseGuides> Guides) : DenoiseFilter;
    public sealed record Lightmap(bool Directional) : DenoiseFilter;
    public sealed record Albedo : DenoiseFilter;
    public sealed record Normal : DenoiseFilter;
}

public sealed record DenoiseGuides(PixelPass Albedo, Option<PixelPass> Normal, bool Clean) {
    public DenoiseGuides Prefiltered(DenoiseQuality quality) =>
        new(new PixelPass.Denoised(Albedo, new DenoiseFilter.Albedo(), quality),
            Normal.Map(PixelPass (normal) => new PixelPass.Denoised(normal, new DenoiseFilter.Normal(), quality)), Clean: true);
}
