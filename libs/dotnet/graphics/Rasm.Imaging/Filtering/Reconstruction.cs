using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DenoiseQuality {
    Fast = 0,
    Balanced = 1,
    High = 2,
}

public enum DenoiseColorEncoding {
    HdrLinear,
    LdrLinear,
    LdrSrgb,
}

public enum UpscaleColorMode {
    Perceptual,
    Linear,
    Hdr,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record DenoiseFilter {
    public sealed record Beauty(Option<DenoiseGuides> Guides, float InputScale = 0f, DenoiseColorEncoding Encoding = DenoiseColorEncoding.HdrLinear) : DenoiseFilter;
    public sealed record Lightmap(bool Directional, float InputScale = 0f) : DenoiseFilter;
    public sealed record Albedo : DenoiseFilter;
    public sealed record Normal : DenoiseFilter;
}

public sealed record DenoiseGuides(PixelPass Albedo, Option<PixelPass> Normal, bool Clean) {
    public DenoiseGuides Prefiltered(DenoiseQuality quality, Option<uint> memoryBudgetMiB = default)
        => Clean ? this : new(new PixelPass.Denoised(Albedo, new DenoiseFilter.Albedo(), quality) { MemoryBudgetMiB = memoryBudgetMiB },
            Normal.Map(PixelPass (normal) => new PixelPass.Denoised(normal, new DenoiseFilter.Normal(), quality) { MemoryBudgetMiB = memoryBudgetMiB }), Clean: true);
}

public sealed class TemporalHistory {
    public Guid Id { get; } = Guid.CreateVersion7();
}

public sealed record TemporalInputs(
    TemporalHistory History, PixelPass Depth, PixelPass Motion, Vector2 Jitter, Vector2 MotionScale, bool DepthReversed, bool Reset,
    float PreExposure = 1f, Option<PixelPass> Exposure = default, Option<PixelPass> Reactive = default);

public sealed record TemporalDenoiseGuides(
    PixelPass DiffuseAlbedo, PixelPass SpecularAlbedo, PixelPass Normal, PixelPass Roughness, Matrix4x4 WorldToView, Matrix4x4 ViewToClip,
    Option<PixelPass> SpecularHitDistance = default, Option<PixelPass> DenoiseStrength = default, Option<PixelPass> TransparencyOverlay = default);

public closed record UpscaleMethod {
    public sealed record Spatial(UpscaleColorMode ColorMode) : UpscaleMethod;
    public sealed record Temporal(TemporalInputs Inputs) : UpscaleMethod;
    public sealed record TemporalDenoised(TemporalInputs Inputs, TemporalDenoiseGuides Guides) : UpscaleMethod;
}
