using System.ComponentModel;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Film;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FilmFlicker(
    [property: Description("Exposure swing of each flicker")] float Depth = 0f,
    [property: Description("Flicker changes per second")] float Rate = 60f,
    int Seed = 0) : IEffect<FilmFlicker> {
    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Depth is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Depth is 0f ? Option<PixelPass>.None
            : Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.Flicker(
                input, Depth, (float)Clock.At(context).TotalSeconds * Rate, HashSeed.Of(NoiseStream.FilmFlicker, Seed))));
}
