using System.ComponentModel;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Picture of a coded stream, which is made from every one before it. A renderer goes on from the nearest it kept")]
public sealed record CodedFrame(
    CodecStream Settings,
    [property: Description("What the encoder is given, in display code values")] Picture Picture,
    [property: Description("Pictures of the stream before this one")] int Number,
    [property: Description("Names the picture with all it comes from, so equal keys show equal pictures")] UInt128 Key,
    [property: Description("An earlier picture of the stream, by its number")] Func<int, Fin<CodedFrame>> Earlier) : ProceduralField {
    public NodaTime.Duration Time { get; init; }

    [Description("Time since the picture before")]
    public NodaTime.Duration Interval { get; init; }

    [Description("Motion of the picture, which the encoder codes it by")]
    public Option<(Picture Vectors, motion_field Field)> Motion { get; init; }

    [Description("Motion that carries what was shown in place of the picture's own, with the seconds of its clip that pass in a second")]
    public Option<(Picture Vectors, motion_field Field, float Pace)> Drag { get; init; }

    [Description("Pictures that stale blocks fall back to")]
    public Seq<Picture> Older { get; init; }

    public HashSeed Seed { get; init; }
}
