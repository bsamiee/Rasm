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
    public sealed record Beauty(Option<DenoiseGuides> Guides) : DenoiseFilter {
        public float InputScale { get; init; }
        public DenoiseColorEncoding Encoding { get; init; }
    }
    public sealed record Lightmap(bool Directional) : DenoiseFilter {
        public float InputScale { get; init; }
    }
    public sealed record Albedo : DenoiseFilter;
    public sealed record Normal : DenoiseFilter;
}

public sealed record DenoiseGuides(PixelPass Albedo, Option<PixelPass> Normal, bool Clean) {
    public DenoiseGuides Prefiltered(DenoiseQuality quality)
        => Clean ? this : new(new PixelPass.Denoised(Albedo, new DenoiseFilter.Albedo(), quality),
            Normal.Map(PixelPass (normal) => new PixelPass.Denoised(normal, new DenoiseFilter.Normal(), quality)), Clean: true);
}

public sealed class TemporalHistory {
    public Guid Id { get; } = Guid.CreateVersion7();
}

public sealed record TemporalInputs(TemporalHistory History, PixelPass Depth, PixelPass Motion, Vector2 Jitter, Vector2 MotionScale, bool DepthReversed, bool Reset) {
    public float PreExposure { get; init; } = 1f;
    public Option<PixelPass> Exposure { get; init; }
    public Option<PixelPass> Reactive { get; init; }
}

public sealed record TemporalDenoiseGuides(PixelPass DiffuseAlbedo, PixelPass SpecularAlbedo, PixelPass Normal, PixelPass Roughness, Matrix4x4 WorldToView, Matrix4x4 ViewToClip) {
    public Option<PixelPass> SpecularHitDistance { get; init; }
    public Option<PixelPass> DenoiseStrength { get; init; }
    public Option<PixelPass> TransparencyOverlay { get; init; }
}

public closed record UpscaleMethod {
    public sealed record Spatial(UpscaleColorMode ColorMode) : UpscaleMethod;
    public sealed record Temporal(TemporalInputs Inputs) : UpscaleMethod;
    public sealed record TemporalDenoised(TemporalInputs Inputs, TemporalDenoiseGuides Guides) : UpscaleMethod;
}
