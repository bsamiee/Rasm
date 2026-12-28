using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalogVideo(
    [property: Description("Standard, wires, channel, tape and receiver the picture passes")] Video_path Path,
    [property: Description("Tape copies made one from another before the receiver, none where the path has no tape")][property: Range(0, 16)] int Copies = 1) : IEffect<AnalogVideo> {
    public static AnalogVideo Default { get; } = new(video_path_vhs);

    public static Seq<EffectLook<AnalogVideo>> Looks { get; } = MediaRecords.Looks(static (Video_path path) => new AnalogVideo(path)).Add(new("third_generation", Default with { Copies = 3 }));

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Path.Samples().Map(size => Some<EffectResult>(input.Recolored(context.Encoded(new Picture.Filtered(
            new Picture.Generated(size, new ProceduralField.VideoReception(context.Decoded(input), Path.After(Clock.At(context).Held), Copies)),
            new ImageFilter.Scale(context.Extent, Sampling.Cubic))))));
}
