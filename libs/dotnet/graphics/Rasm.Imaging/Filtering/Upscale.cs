using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UpscaleColorMode {
    Perceptual = 0,
    Linear = 1,
    Hdr = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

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

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record UpscaleMethod {
    public sealed record Spatial(UpscaleColorMode ColorMode) : UpscaleMethod;
    public sealed record Temporal(TemporalInputs Inputs) : UpscaleMethod;
    public sealed record TemporalDenoised(TemporalInputs Inputs, TemporalDenoiseGuides Guides) : UpscaleMethod;
}
