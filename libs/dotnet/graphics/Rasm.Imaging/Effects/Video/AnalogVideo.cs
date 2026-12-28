using System.ComponentModel;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalogVideo(
    [property: Description("Camera, wires, tapes and set the picture passes, with what bends the signal between them")] Video_path Path) : IEffect<AnalogVideo> {
    public static AnalogVideo Default { get; } = new(video_path_vhs);

    public static Seq<EffectLook<AnalogVideo>> Looks { get; } = MediaRecords.Looks(static (Video_path path) => new AnalogVideo(path));

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Path.Shown.Map(size => Some<EffectResult>(input.Recolored(context.Encoded(new PixelPass.Filtered(
            new PixelPass.Generated(size, new ProceduralField.VideoReception(context.Decoded(input), Path.After(Clock.At(context).Held))),
            new ImageFilter.Scale(context.Extent, Sampling.Cubic))))));
}
