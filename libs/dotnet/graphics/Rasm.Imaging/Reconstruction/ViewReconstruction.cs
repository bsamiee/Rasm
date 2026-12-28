using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UpscaleColorMode {
    Perceptual,
    Linear,
    Hdr,
}

public sealed record TemporalDenoiseGuides(
    Picture DiffuseAlbedo, Picture SpecularAlbedo, Picture Normal, Picture Roughness) {
    public Option<Picture> Reflections { get; init; }

    public Option<Picture> Strength { get; init; }

    public Option<Picture> Overlay { get; init; }
}

public sealed record Accumulation {
    public static Accumulation Default { get; } = new();

    public static Accumulation Still { get; } = new() { HalfLife = None, Clip = float.PositiveInfinity, Frames = 4096f };

    public Option<NodaTime.Duration> HalfLife { get; init; } = Some(NodaTime.Duration.FromSeconds(0.5d));

    public float Frames { get; init; } = 64f;

    public NodaTime.Duration Response { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

    public float Clip { get; init; } = 1.25f;

    public float Certainty { get; init; } = 3f;

    public float Separation { get; init; } = 0.02f;

    public Angle Turn { get; init; } = Angle.FromDegrees(25);

    [Range(0, 16)] public int Rounds { get; init; } = 4;

    public float Settled { get; init; } = 32f;
}

public sealed partial record ObjectMotion {
    public Matrix4x4 PreviousFromCurrent { get; init; } = Matrix4x4.Identity;
}

public sealed record CameraMotion(Camera Current, Camera Previous) {
    public Vector2 Jitter { get; init; }

    public Option<Picture> Changes { get; init; }

    public Option<(Picture Identifiers, Seq<ObjectMotion> Objects)> Moved { get; init; }
}

public readonly union SurfaceMotion(Picture, CameraMotion);

public closed record ViewReconstruction {
    public sealed record Spatial(UpscaleColorMode ColorMode) : ViewReconstruction;

    public sealed record Temporal(
        Picture Depth,
        Picture Motion,
        shading_camera_view View) : ViewReconstruction {
        public shading_motion_field Vectors { get; init; } = ShadingTypes.shading_motion_field_displacement(-1f);

        public Option<TemporalDenoiseGuides> Guides { get; init; }

        public bool MotionJittered { get; init; }

        public Option<Rectangle> Filled { get; init; }

        public float PreExposure { get; init; } = 1f;

        public Option<Picture> Exposure { get; init; }

        public bool Exposed { get; init; }

        public Option<Picture> Reactive { get; init; }
    }

    public sealed record Interpolated(Temporal Frame, NodaTime.Duration Interval) : ViewReconstruction {
        public Option<Picture> Previous { get; init; }

        public Option<(Picture Picture, bool Composited)> Overlay { get; init; }

        public Option<Picture> Distortion { get; init; }
    }

    public sealed record Refined(
        Option<Picture> Light,
        uint Frame) : ViewReconstruction {
        public Vector2 Jitter { get; init; }

        [Range(1f, 65535f)] public float Samples { get; init; } = 1f;

        [Range(1f, 65535f)] public float Settled { get; init; } = 256f;
    }

    public sealed record Accumulated(
        Picture Depth,
        SurfaceMotion Motion,
        NodaTime.Duration Interval) : ViewReconstruction {
        public Accumulation Settings { get; init; } = Accumulation.Default;

        public shading_motion_field Vectors { get; init; } = ShadingTypes.shading_motion_field_displacement(-1f);

        public Option<(Picture Light, Option<Picture> Distances, Option<Picture> Roughness)> Mirrored { get; init; }

        public Option<Picture> Normal { get; init; }

        public Option<Picture> DiffuseAlbedo { get; init; }

        public Option<Picture> SpecularAlbedo { get; init; }

        public float Exposure { get; init; } = 1f;

        public NodaTime.Duration Antialiasing { get; init; } = NodaTime.Duration.Zero;
    }
}
