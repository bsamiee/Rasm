using System.Drawing;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmPhotograph(FilmProcess Process, FilmFrame Frame) : IEffect<FilmPhotograph> {
    public static FilmPhotograph Default { get; } = new(FilmProcess.Default, FilmFrame.Cinema35);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia, FilmFrame.Still35);
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide, FilmFrame.Still35);
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking, FilmFrame.Still35);
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten, FilmFrame.Super16 with { PrintWear = FilmWear.Vintage, Gate = FilmGate.Default });
    public static FilmPhotograph RetroGrainy { get; } = new(FilmProcess.Tungsten with { Negative = new(Push: 2f), Exposure = -2f }, FilmFrame.Super8);
    public static FilmPhotograph Damaged { get; } = new(FilmProcess.Default, FilmFrame.Cinema35 with { CameraWear = FilmWear.Dusty, PrintWear = FilmWear.Damaged, Gate = FilmGate.Default });

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        return Process.Developed(context.Decoded(input), extent, Frame.At(Clock.At(context).Held), context.Working, origin, stream: context.Stream).Map(picture => Some<EffectResult>(context.Encoded(picture)));
    }

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };
}
