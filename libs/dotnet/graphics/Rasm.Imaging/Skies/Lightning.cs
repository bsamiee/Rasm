using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record LightningWay {
    public sealed record Flat : LightningWay {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;

        public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f);

        [Range(1e-3d, double.PositiveInfinity)]
        [Usual(0.1d, 5000d)]
        public UnitsNet.Length Side { get; init; } = UnitsNet.Length.FromKilometers(1);
    }

    public sealed record Through(params Seq<Vector3> Places) : LightningWay;
}

public sealed record Lightning : IEffect<Lightning> {
    public static Lightning Default { get; } = new();
    public static Lightning Arc { get; } = new() {
        Way = new LightningWay.Flat { Side = UnitsNet.Length.FromMeters(1) }, Channel = LightningChannel.Arc, Air = UnitsNet.Length.FromMillimeters(20), Rate = 4f,
    };

    public static Lightning Neon { get; } = Arc with { Gas = LightningGas.Neon };
    public static Lightning Argon { get; } = Arc with { Gas = LightningGas.Argon };
    public static Lightning Xenon { get; } = Arc with { Gas = LightningGas.Xenon };

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public LightningWay Way { get; init; } = new LightningWay.Flat();

    public LightningChannel Channel { get; init; } = LightningChannel.CloudToGround;

    public LightningFlash Flash { get; init; } = LightningFlash.Storm;

    public LightningGas Gas { get; init; } = LightningGas.Air;

    [Range(0d, 100d)]
    [Usual(0d, 5d)]
    public float Rate { get; init; } = 0.5f;

    [Range(-32d, 32d)]
    [Usual(-2d, 10d)]
    public float Radiance { get; init; } = 2.4f;

    [Range(-32d, 4d)]
    [Usual(-4d, 0d)]
    public Option<float> Glow { get; init; } = -0.3f;

    [Range(0d, double.PositiveInfinity)]
    [Usual(0.01d, 100d)]
    public UnitsNet.Length Air { get; init; } = UnitsNet.Length.FromMeters(15);

    [Range(-24d, 24d)]
    [Usual(0d, 2d)]
    public float SceneFlash { get; init; }

    [Range(0d, 60d)]
    [Usual(0d, 0.05d)]
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(1d / 48d);

    public int Seed { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public EffectNeeds Needs => (Rate is 0f ? EffectNeeds.None : Clock.Needs) with { OptionalGuides = Way is LightningWay.Through ? [PlaneRole.Depth] : [] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Seen(context).Map(bolt => Some<EffectResult>(
            context.Generated(bolt with { Scene = Some(input.Converted(context.Encoding, s_light)) }).Converted(s_light, context.Encoding)));

    public Fin<LightningBolt> Seen(EffectContext context) {
        bool still = Rate is 0f || context.Time.IsNone;
        double flashes = Rate * Clock.At(context).Held.TotalSeconds;
        double flash = double.Floor(flashes);
        Lightning held = still ? this with { Channel = Channel with { Speed = UnitsNet.Speed.Zero }, Shutter = NodaTime.Duration.Zero } : this;
        return (Way switch {
            LightningWay.Flat flat => from camera in context.Flat(flat.Placement, flat.Side)
                                      let end = (float)flat.Side.Meters * (float)flat.Length / 2f * Vector3.UnitZ
                                      select new LightningBolt(
                                          held with { Channel = held.Channel with { Bends = held.Channel.Bends with { Facing = Vector3.UnitY } } }, camera, [end, -end]),
            LightningWay.Through { Places: var places } => context.View.Map(camera => new LightningBolt(held, camera, places) { Depth = context.Guide(PlaneRole.Depth) }),
        }).Map(bolt => bolt with { Elapsed = still ? 0d : (flashes - flash) / Rate, Seed = context.Seeded(Seed, uint.CreateTruncating((long)flash)) });
    }
}

public sealed record LightningBolt(Lightning Settings, Camera Camera, Seq<Vector3> Places) : PictureGenerator {
    public double Elapsed { get; init; }
    public HashSeed Seed { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
}
