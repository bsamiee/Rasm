using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SensorNoise(
    [property: Description("Photon noise deviation at middle gray")] float Shot,
    [property: Description("Noise floor deviation that no light level changes")] float Read,
    [property: Description("0 draws one noise for every channel, 1 its own noise per channel")][property: Range(0f, 1f)] float Chroma,
    int Seed) : IEffect<SensorNoise>, IDomains<SensorNoise> {
    public static Seq<DomainRule<SensorNoise>> Domains { get; } = [
        DomainRule.Of(static (SensorNoise state) => state.Shot, static _ => Scale.Free.Within(0d, 1d) with { Usual = Some((0d, 0.2d)) }),
    ];

    public static SensorNoise Default { get; } = new(0.046875f * float.Sqrt(Metering.MiddleGray), 0.0015f, 0.65f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    [Description("ISO sensitivity with photon and read noise calibrated at ISO 800")]
    [Range(1, int.MaxValue)]
    public int Iso { get; init; } = 800;

    [Description("Deviation of the readout offset common to one sensor row")]
    public float Row { get; init; }

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));
    public Scatter HotPixels { get; init; } = new(ShortSideLength.Create(0.04f), ShortSideLength.Create(PixelExtent.Reference.Share(1d))) { Density = 0f };
    public Option<HotPixelResponse> HotResponse { get; init; }

    public bool Idle => this is { Shot: 0f, Read: 0f, Row: 0f } && HotPixels.IsEmpty;

    public EffectNeeds Needs => HotPixels.Timed(Clock) + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(Iso > 0, ImagingReason.Range, Iso)
           let sample = Clock.At(context)
           from hot in context.Scattered(input, HotPixels with { Seed = Seed ^ HotPixels.Seed }, sample.Time)
           from pass in GrainNoise.Photon(input, Shot, Read, Chroma, context.Exposure - double.Log2((double)Iso / Default.Iso), context.Working,
               context.Seeded(Seed, sample.Period), Size, Row, hot, HotResponse, context.Window)
           select Some<EffectResult>(pass);
}
