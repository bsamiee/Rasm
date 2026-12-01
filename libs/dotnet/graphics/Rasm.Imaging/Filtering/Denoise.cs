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
    public sealed record Beauty : DenoiseFilter;
    public sealed record Lightmap(bool Directional) : DenoiseFilter;
    public sealed record Albedo : DenoiseFilter;
    public sealed record Normal : DenoiseFilter;
}

public sealed record DenoiseGuides(PixelPass Albedo, Option<PixelPass> Normal, bool Clean) {
    public Seq<PixelPass> Inputs => Albedo.Cons(Normal.ToSeq());

    public DenoiseGuides Prefiltered(DenoiseQuality quality) =>
        new(new PixelPass.Denoised(Albedo, None, new DenoiseFilter.Albedo(), quality),
            Normal.Map(PixelPass (normal) => new PixelPass.Denoised(normal, None, new DenoiseFilter.Normal(), quality)), Clean: true);
}
