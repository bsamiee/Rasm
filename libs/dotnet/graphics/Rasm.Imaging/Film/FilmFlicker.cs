using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmFlicker(
    [property: Description("Exposure swing in stops")][property: Usual(0d, 0.5d)] float Depth = 0.03f,
    [property: Description("Flicker changes per second")] float Rate = 12f,
    int Seed = 0) : IEffect<FilmFlicker> {
    private static readonly PixelExtent s_lamp = PixelExtent.Validated(1, 1).ThrowIfFail();

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public Octaves Flutter { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    public bool Idle => Depth is 0f;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.FlickerGain(new Picture.Generated(
            s_lamp, new ProceduralField.FlickerStops(Depth, (float)(Clock.At(context).Held.TotalSeconds * Rate), Flutter, context.Seeded(Seed))))));
}
