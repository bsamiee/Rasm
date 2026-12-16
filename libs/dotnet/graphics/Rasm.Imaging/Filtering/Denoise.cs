using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DenoiseQuality {
    Fast = 0,
    Balanced = 1,
    High = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record DenoiseFilter {
    public sealed record Beauty(Option<DenoiseGuides> Guides) : DenoiseFilter;
    public sealed record Lightmap(bool Directional) : DenoiseFilter;
    public sealed record Albedo : DenoiseFilter;
    public sealed record Normal : DenoiseFilter;
}

public sealed record DenoiseGuides(PixelPass Albedo, Option<PixelPass> Normal, bool Clean) {
    public DenoiseGuides Prefiltered(DenoiseQuality quality)
        => Clean ? this : new(new PixelPass.Denoised(Albedo, new DenoiseFilter.Albedo(), quality),
            Normal.Map(PixelPass (normal) => new PixelPass.Denoised(normal, new DenoiseFilter.Normal(), quality)), Clean: true);
}
