using System.ComponentModel;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalogVideo(
    [property: Description("Camera, wires, tapes and set the picture passes, with what bends the signal between them")] Video_path Path) : IEffect<AnalogVideo> {
    public static AnalogVideo Default { get; } = new(video_path_vhs);

    public static Seq<EffectLook<AnalogVideo>> Looks { get; } = MediaRecords.Looks(static (Video_path path) => new AnalogVideo(path));

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Path.Shown.Map(size => Some<EffectResult>(input.Recolored(context.Encoded(new Picture.Filtered(
            new Picture.Generated(size, new ProceduralField.VideoReception(context.Decoded(input), Path.After(Clock.At(context).Held))),
            new ImageFilter.Scale(context.Extent, Sampling.Cubic))))));
}
