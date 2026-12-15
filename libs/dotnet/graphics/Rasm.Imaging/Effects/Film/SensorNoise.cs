using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Effects.Film;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SensorNoise(
    [property: Description("Photon noise deviation at middle gray")] float Shot,
    [property: Description("Noise floor deviation that no light level changes")] float Read,
    [property: Description("0 draws one noise for every channel, 1 its own noise per channel"), Range(0f, 1f)] float Chroma,
    int Seed) : IEffect<SensorNoise> {
    public static SensorNoise Default { get; } = new(0.046875f * float.Sqrt(Metering.MiddleGray), 0f, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Silent => this is { Shot: 0f, Read: 0f };

    public EffectNeeds Needs => Silent ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Silent ? Option<PixelPass>.None
            : GrainNoise.Photon(input, Shot, Read, Chroma, context.Exposure, context.Working, HashSeed.Of(NoiseStream.SensorNoise, Seed, Hold.Period(Clock.At(context))))
                .Map(static pass => Some(pass));
}
