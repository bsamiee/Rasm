using System.ComponentModel;
using System.Numerics;
using UnitsNet;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UpscaleColorMode {
    Perceptual,
    Linear,
    Hdr,
}

public sealed class TemporalHistory {
    public Guid Id { get; } = Guid.CreateVersion7();
}

public sealed record TemporalInputs(
    TemporalHistory History, Picture Depth, Picture Motion, Vector2 Jitter, Vector2 MotionScale, bool DepthReversed, bool Reset,
    float PreExposure = 1f, Option<Picture> Exposure = default, Option<Picture> Reactive = default);

public sealed record TemporalDenoiseGuides(
    Picture DiffuseAlbedo, Picture SpecularAlbedo, Picture Normal, Picture Roughness, Matrix4x4 WorldToView, Matrix4x4 ViewToClip,
    Option<Picture> SpecularHitDistance = default, Option<Picture> DenoiseStrength = default, Option<Picture> TransparencyOverlay = default);

public closed record UpscaleMethod {
    public sealed record Spatial(UpscaleColorMode ColorMode) : UpscaleMethod;
    public sealed record Temporal(TemporalInputs Inputs) : UpscaleMethod;
    public sealed record TemporalDenoised(TemporalInputs Inputs, TemporalDenoiseGuides Guides) : UpscaleMethod;

    [Description("Frame between the picture and the one before it, both at the size of the result")]
    public sealed record Interpolated(
        TemporalInputs Frame, Picture Previous, [property: Description("Time between the two pictures")] NodaTime.Duration Interval,
        float Near, float Far, Angle VerticalFieldOfView) : UpscaleMethod {
        [Description("Overlay the new frame carries, and whether it already holds the picture beneath it")]
        public Option<(Picture Picture, bool Composited)> Overlay { get; init; }
    }

    [Description("Running mean of a sampled layer MetalFX takes no part in, like occlusion, shadow, fog or cloud")]
    public sealed record Accumulated(
        TemporalHistory History,
        [property: Description("Meters to the surface of each pixel")] Picture Depth,
        [property: Description("Pixels to the previous place, trust from 0 to 1, and the change of distance in meters")] Picture Motion,
        [property: Description("Time since the previous frame")] NodaTime.Duration Interval) : UpscaleMethod {
        [Description("Unit normal in world space, the sign of the tangent in the fourth channel")]
        public Option<Picture> Normal { get; init; }
        public Accumulation Settings { get; init; } = Accumulation.Default;
        [Description("Exposure of this picture over that of the one before, 1 for light in scene units")]
        public float Exposure { get; init; } = 1f;
        [Description("Smoothing of the shown picture where history is short, which leaves the history itself as gathered")]
        public Option<AccumulationFilter> Filter { get; init; }
        public bool Reset { get; init; }
    }
}
