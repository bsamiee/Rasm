using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;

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

public sealed record Accumulation {
    public static Accumulation Default { get; } = new();

    [Description("Time in which the weight of a frame halves")]
    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(0.5d);

    [Description("Time in which the short memory halves that tells a change of light from noise")]
    public NodaTime.Duration Response { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

    [Description("Deviations history may lie from its neighborhood, infinite for no limit")]
    public float Clip { get; init; } = 1.25f;

    [Description("Standard errors that count as a change of light, infinite to keep history through any")]
    public float Certainty { get; init; } = 3f;

    [Description("Share of its distance a surface may be off and still be the same one")]
    public float Separation { get; init; } = 0.02f;

    [Description("Angle a surface may turn and still be the same one")]
    public Angle Turn { get; init; } = Angle.FromDegrees(25);

    public bool IsValid => Clip > 0f && Certainty > 0f && Separation > 0f && Turn > Angle.Zero;
}

public sealed record AccumulationFilter {
    public static AccumulationFilter Default { get; } = new();

    [Description("Passes that let a pixel borrow light from its own surface, each reaching twice as far as the one before")]
    public int Rounds { get; init; } = 4;

    [Description("Samples after which a pixel keeps its own light")]
    public float Settled { get; init; } = 32f;

    public bool IsValid => Rounds is > 0 and < 32 && Settled > 0f;
}

public closed record UpscaleMethod {
    public sealed record Spatial(UpscaleColorMode ColorMode) : UpscaleMethod;
    public sealed record Temporal(TemporalInputs Inputs) : UpscaleMethod;
    public sealed record TemporalDenoised(TemporalInputs Inputs, TemporalDenoiseGuides Guides) : UpscaleMethod;

    [Description("Frame between the picture and the one before it, both at the size of the result")]
    public sealed record Interpolated(
        TemporalInputs Frame, PixelPass Previous, [property: Description("Time between the two pictures")] NodaTime.Duration Interval,
        float Near, float Far, Angle VerticalFieldOfView) : UpscaleMethod {
        [Description("Overlay the new frame carries, and whether it already holds the picture beneath it")]
        public Option<(PixelPass Picture, bool Composited)> Overlay { get; init; }
    }

    [Description("Running mean of a sampled layer MetalFX takes no part in, like occlusion, shadow, fog or cloud")]
    public sealed record Accumulated(
        TemporalHistory History,
        [property: Description("Meters to the surface of each pixel")] PixelPass Depth,
        [property: Description("Pixels to the previous place, trust from 0 to 1, and the change of distance in meters")] PixelPass Motion,
        [property: Description("Time since the previous frame")] NodaTime.Duration Interval) : UpscaleMethod {
        [Description("Unit normal in world space, the sign of the tangent in the fourth channel")]
        public Option<PixelPass> Normal { get; init; }
        public Accumulation Settings { get; init; } = Accumulation.Default;
        [Description("Exposure of this picture over that of the one before, 1 for light in scene units")]
        public float Exposure { get; init; } = 1f;
        [Description("Smoothing of the shown picture where history is short, which leaves the history itself as gathered")]
        public Option<AccumulationFilter> Filter { get; init; }
        public bool Reset { get; init; }
    }
}
