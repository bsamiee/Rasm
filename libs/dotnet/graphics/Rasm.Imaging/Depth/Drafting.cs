using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Drafting : ProceduralField {
    public sealed record SurfaceMarks(Camera Camera, Picture Positions, Seq<SurfaceMark> Marks, MarkPaper Paper) : Drafting {
        public Option<Picture> NormalMap { get; init; }

        [Description("Picture whose tone sets the ink, with what counts of its red, green and blue and the tones that take no ink and all of it")]
        public Option<(Picture Picture, Vector3 Weights, LevelRange Range)> Tone { get; init; }

        [Description("Power of the eye that spaces the tones between")]
        public float Gamma { get; init; } = 1f;
        public Vector4 Ground { get; init; }

        [Description("Color and width in pixels of a line along the edge of the marked surface")]
        public Option<(Vector4 Color, int Width)> Outline { get; init; }

        [Description("Distance from the eye at which marks have faded")]
        public Option<UnitsNet.Length> Reach { get; init; }
        public uint Seed { get; init; }
    }

    public sealed record Bands(
        Picture Scalar, ChannelSource Channel, Isolines Contours, float LineWidth, float IndexWidth, RampTable Ramp, Vector4 Ink, Option<Picture> LabelMask = default) : Drafting;
}
