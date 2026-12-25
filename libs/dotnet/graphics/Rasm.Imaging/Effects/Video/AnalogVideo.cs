using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalogVideo(
    [property: Description("Raster, wires, channel, tape and receiver the picture passes")] Video_path Path,
    [property: Description("Tape copies between the source and the receiver, 0 for a live picture")][property: Range(0, 16)] int Copies = 0) : IEffect<AnalogVideo> {
    public static AnalogVideo Composite { get; } = new(new Video_path {
        raster = video_raster_ntsc, wiring = Video_wiring.composite, source = video_band_ntsc, channel = video_channel_cable, tape = video_tape_none, receiver = video_receiver_portable, camera = 2.2f,
    });

    public static AnalogVideo Default { get; } = Taped(video_tape_vhs);
    public static AnalogVideo VhsLongPlay { get; } = Taped(video_tape_vhs_long_play);
    public static AnalogVideo SuperVhs { get; } = Taped(video_tape_super_vhs);
    public static AnalogVideo BetacamSp { get; } = Taped(video_tape_betacam_sp);
    public static AnalogVideo ThirdGeneration { get; } = Default with { Copies = 3 };
    public static AnalogVideo Antenna { get; } = Received(video_channel_antenna);
    public static AnalogVideo FringeReception { get; } = Received(video_channel_fringe);
    public static AnalogVideo EmptyChannel { get; } = Received(video_channel_empty);
    public static AnalogVideo CombFilter { get; } = Composite with { Path = Composite.Path with { receiver = video_receiver_comb } };
    public static AnalogVideo Console { get; } = Composite with { Path = Composite.Path with { raster = video_raster_nes, source = video_band_console } };
    public static AnalogVideo Pal { get; } = Composite with { Path = Composite.Path with { raster = video_raster_pal, source = video_band_pal, receiver = video_receiver_pal } };
    public static AnalogVideo Secam { get; } = Composite with { Path = Composite.Path with { raster = video_raster_secam, source = video_band_secam, receiver = video_receiver_pal } };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from size in Path.raster.Samples
           let path = Path with { frame = unchecked(Path.frame + Path.raster.Frame(Clock.At(context).Held.TotalSeconds)) }
           let received = new PixelPass.Generated(size, new ProceduralField.VideoReception(context.Decoded(input), path, Copies))
           let shown = context.Encoded(new PixelPass.Filtered(received, new ImageFilter.Scale(context.Extent, Sampling.Cubic)))
           select Some<EffectResult>(input.Recolored(shown));

    private static AnalogVideo Taped(Video_tape tape) => Composite with { Path = Composite.Path with { tape = tape }, Copies = 1 };

    private static AnalogVideo Received(Video_channel channel) => Composite with { Path = Composite.Path with { channel = channel } };
}
