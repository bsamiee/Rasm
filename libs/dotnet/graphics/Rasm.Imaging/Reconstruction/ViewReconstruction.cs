using System.ComponentModel;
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

[Description("What a noisy picture shows without its noise, which cleans it while it is enlarged")]
public sealed record TemporalDenoiseGuides(
    Picture DiffuseAlbedo, Picture SpecularAlbedo, [property: Description("Unit normal in world space")] Picture Normal, Picture Roughness) {
    [Description("Meters along the ray from the surface to the image mirrored there")]
    public Option<Picture> Reflections { get; init; }

    [Description("1 where the picture is to stay as it is")]
    public Option<Picture> Strength { get; init; }

    [Description("Transparent things over the scene, linear color with their coverage in alpha")]
    public Option<Picture> Overlay { get; init; }
}

public sealed record Accumulation {
    public static Accumulation Default { get; } = new();

    [Description("Settings for a view at rest, which gathers every frame alike")]
    public static Accumulation Still { get; } = new() { HalfLife = None, Clip = float.PositiveInfinity, Frames = 4096f };

    [Description("Time in which the weight of a frame halves, unset to weigh every frame alike")]
    public Option<NodaTime.Duration> HalfLife { get; init; } = Some(NodaTime.Duration.FromSeconds(0.5d));

    [Description("Most frames a mean holds. Up to 64 it is kept in 16 bits, above that in 32")]
    public float Frames { get; init; } = 64f;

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

    [Description("Passes that let a pixel with a short history borrow light from its own surface, each reaching twice as far. They smooth the shown picture alone, and 0 shows it as gathered")]
    [Range(0, 16)] public int Rounds { get; init; } = 4;

    [Description("Samples after which a pixel keeps its own light")]
    public float Settled { get; init; } = 32f;
}

[Description("Things that move together, by the numbers a picture of identifiers gives them")]
public sealed record ObjectMotion(
    [property: Description("First of the numbers that move together")] uint First,
    [property: Description("How many numbers from the first move together")] uint Count,
    [property: Description("Takes a point of the object to where it stood in the frame before, its translation in the last row")] Matrix4x4 PreviousFromCurrent) {
    [Description("Share of its history the object gives up")]
    [Range(0f, 1f)] public float Reactivity { get; init; }
}

[Description("Motion found from depth and the cameras of two frames, equal for a view at rest")]
public sealed record CameraMotion(Camera Current, Camera Previous) {
    [Description("Pixels the whole picture is moved right and down in this frame")]
    public Vector2 Jitter { get; init; }

    [Description("Share of its history each pixel gives up, 1 where a material was edited or a screen shows something new")]
    public Option<Picture> Changes { get; init; }

    [Description("Number of the object each pixel shows, counted from 0, and how those objects moved")]
    public Option<(Picture Identifiers, Seq<ObjectMotion> Objects)> Moved { get; init; }
}

[Description("A picture of motion, or the cameras it is found from")]
public readonly union SurfaceMotion(Picture, CameraMotion);

public closed record ViewReconstruction {
    [Description("The picture enlarged on its own")]
    public sealed record Spatial(UpscaleColorMode ColorMode) : ViewReconstruction;

    [Description("The picture enlarged with the detail of the frames before it")]
    public sealed record Temporal(
        [property: Description("Distance to the surface of each pixel, as the view stores it")] Picture Depth,
        [property: Description("Way of each point to its place in the frame before")] Picture Motion,
        [property: Description("How depth is stored and the pixels the whole picture is moved right and down in this frame. Guides and a picture between two read the camera as well, which "
            + "shading_camera_view_of makes of two matrices")] shading_camera_view View) : ViewReconstruction {
        [Description("What the numbers of the motion picture mean, as Velocity writes them unless stated. They lead to the frame before, along the sides of the picture")]
        public shading_motion_field Vectors { get; init; } = ShadingTypes.shading_motion_field_displacement(-1f);

        [Description("Removes noise on the way")]
        public Option<TemporalDenoiseGuides> Guides { get; init; }

        [Description("Whether motion also holds the change of jitter")]
        public bool MotionJittered { get; init; }

        [Description("Part of the pictures the renderer filled, all of them when unset. It has the shape of the result, to within a pixel")]
        public Option<Rectangle> Filled { get; init; }

        [Description("Factor the picture was already multiplied by")]
        public float PreExposure { get; init; } = 1f;

        [Description("Factor to multiply the picture by. Without one it is measured in each frame that isn't exposed yet")]
        public Option<Picture> Exposure { get; init; }

        [Description("Whether the picture already stands at its exposure, so none is measured")]
        public bool Exposed { get; init; }

        [Description("Share of its history each pixel gives up, 1 where no vector follows what it shows")]
        public Option<Picture> Reactive { get; init; }
    }

    [Description("The picture between this one and the one before it, both at the size of the result")]
    public sealed record Interpolated(Temporal Frame, [property: Description("Time between the two pictures")] NodaTime.Duration Interval) : ViewReconstruction {
        [Description("The picture before this one, kept from the last frame when unset")]
        public Option<Picture> Previous { get; init; }

        [Description("Interface to lay over the new picture, and whether it already holds the picture beneath it")]
        public Option<(Picture Picture, bool Composited)> Overlay { get; init; }

        [Description("Where a lens moves each pixel of the result")]
        public Option<Picture> Distortion { get; init; }
    }

    [Description("The picture of a moving view, as a scaler or a filter cleaned it at any size, led over to the light itself while the view rests. The light takes its place without a jump and ends at the true picture. "
        + "Keep this step while the view moves too, as histories start anew when the steps of a frame change")]
    public sealed record Refined(
        [property: Description("Linear light of this frame as large as the result or smaller, every ray through the moved middle of its pixel. A pixel that holds no number was not drawn. "
            + "None while the view moves, which shows the cleaned picture alone")] Option<Picture> Light,
        [property: Description("Frames gathered since the view, its light or what it shows last changed, 0 to start anew")] uint Frame) : ViewReconstruction {
        [Description("Pixels of the light the whole picture is moved right and down in this frame")]
        public Vector2 Jitter { get; init; }

        [Description("Samples each pixel of the light holds")]
        [Range(1f, 65535f)] public float Samples { get; init; } = 1f;

        [Description("Samples after which a pixel shows its own light alone. Its share grows evenly up to there, so no picture on the way has more grain than the last")]
        [Range(1f, 65535f)] public float Settled { get; init; } = 256f;
    }

    [Description("Running mean of a sampled layer, like light of a few samples a pixel, occlusion, shadow, fog or cloud")]
    public sealed record Accumulated(
        [property: Description("Meters to the surface of each pixel")] Picture Depth,
        SurfaceMotion Motion,
        [property: Description("Time since the previous frame")] NodaTime.Duration Interval) : ViewReconstruction {
        public Accumulation Settings { get; init; } = Accumulation.Default;

        [Description("What the numbers of a picture of motion mean, as Velocity writes them unless stated: pixels to the previous place, trust from 0 to 1, and the change of distance in meters")]
        public shading_motion_field Vectors { get; init; } = ShadingTypes.shading_motion_field_displacement(-1f);

        [Description("Part of the light that is mirrored, which gathers apart from the rest. It moves with its image where motion is found from cameras, and with its surface beside a picture of motion. "
            + "Distances are meters along the ray from the surface to that image, below 0 where a pane before it mirrors something nearer. Without roughness the mirror is clear")]
        public Option<(Picture Light, Option<Picture> Distances, Option<Picture> Roughness)> Mirrored { get; init; }

        [Description("Unit normal in world space, the sign of the tangent in the fourth channel")]
        public Option<Picture> Normal { get; init; }

        [Description("Share of light the surface scatters, divided out while light gathers so the grain of a material stays sharp")]
        public Option<Picture> DiffuseAlbedo { get; init; }

        [Description("Share of light the surface mirrors straight on, divided out the same way")]
        public Option<Picture> SpecularAlbedo { get; init; }

        [Description("Exposure of this picture over that of the one before, 1 for light in scene units")]
        public float Exposure { get; init; } = 1f;

        [Description("Time in which the finished picture forgets half of what it showed, for a view moved within its pixel each frame. Zero averages nothing")]
        public NodaTime.Duration Antialiasing { get; init; } = NodaTime.Duration.Zero;
    }
}
