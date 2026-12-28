using System.ComponentModel;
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

[Description("Where a bolt runs")]
public closed record LightningWay {
    [Description("Down the picture")]
    public sealed record Flat : LightningWay {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;

        [Description("Distance between its two ends")]
        public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f);

        [Description("Distance the short side of the picture stands for, against which the width of the bolt and its glow are measured"), Range(1e-3d, double.PositiveInfinity), Usual(0.1d, 5000d)]
        public UnitsNet.Length Side { get; init; } = UnitsNet.Length.FromKilometers(1);
    }

    [Description("Through places of the world in their order to the one it strikes, seen by the camera and hidden by what stands before it")]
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

    [Description("Width of the bolt, its bends and its forks")]
    public LightningChannel Channel { get; init; } = LightningChannel.CloudToGround;

    [Description("Strokes that follow each other down one channel, and how each fades")]
    public LightningFlash Flash { get; init; } = LightningFlash.Storm;

    [Description("Colors of the gas that glows")]
    public LightningGas Gas { get; init; } = LightningGas.Air;

    [Description("Flashes each second, each a new bolt. 0 holds one at its brightest"), Range(0d, 100d), Usual(0d, 5d)]
    public float Rate { get; init; } = 0.5f;

    [Description("Brightness of the bolt in stops"), Range(-32d, 32d), Usual(-2d, 10d)]
    public float Radiance { get; init; } = 2.4f;

    [Description("Light at the edge of the bolt in stops relative to its core. None for a bare channel"), Range(-32d, 4d), Usual(-4d, 0d)]
    public Option<float> Glow { get; init; } = -0.3f;

    [Description("Distance over which the air lets 1/e of that light through"), Range(0d, double.PositiveInfinity), Usual(0.01d, 100d)]
    public UnitsNet.Length Air { get; init; } = UnitsNet.Length.FromMeters(15);

    [Description("Stops of light the whole picture gains at the peak"), Range(-24d, 24d), Usual(0d, 2d)]
    public float SceneFlash { get; init; }

    [Description("Time each frame is exposed for, over which strokes are averaged"), Range(0d, 60d), Usual(0d, 0.05d)]
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(1d / 48d);

    public int Seed { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public EffectNeeds Needs => (Rate is 0f ? EffectNeeds.None : Clock.Needs) with { OptionalGuides = Way is LightningWay.Through ? [PlaneRole.Depth] : [] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Seen(context).Map(bolt => Some<EffectResult>(
            context.Field(bolt with { Scene = Some(input.Converted(context.Encoding, s_light)) }).Converted(s_light, context.Encoding)));

    [Description("The bolt a picture shows at its time")]
    public Fin<ProceduralField.Bolt> Seen(EffectContext context) {
        bool still = Rate is 0f || context.Time.IsNone;
        double flashes = Rate * Clock.At(context).Held.TotalSeconds;
        double flash = double.Floor(flashes);
        Lightning held = still ? this with { Channel = Channel with { Speed = UnitsNet.Speed.Zero }, Shutter = NodaTime.Duration.Zero } : this;
        return (Way switch {
            LightningWay.Flat flat => from window in ViewWindow.Centered((float)flat.Side.Meters * context.Extent.Width / context.Extent.ShortSide, context.Extent)
                                      let down = Vector2.Transform(new Vector2(0f, -(float)flat.Length / 2f), Matrix3x2.CreateRotation((float)flat.Placement.Rotation.Radians))
                                      let middle = DistanceField.Point(context.Extent, flat.Placement.Center)
                                      let sheet = (float)flat.Side.Meters
                                      select new ProceduralField.Bolt(
                                          held with { Channel = held.Channel with { Bends = held.Channel.Bends with { Facing = Vector3.UnitZ } } },
                                          new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new Projection.Orthographic(context.Extent, window), None),
                                          [new Vector3(sheet * (middle - down), 0f), new Vector3(sheet * (middle + down), 0f)]),
            LightningWay.Through { Places: var places } => context.View.Map(camera => new ProceduralField.Bolt(held, camera, places) { Depth = context.Guide(PlaneRole.Depth) }),
        }).Map(bolt => bolt with { Elapsed = still ? 0d : (flashes - flash) / Rate, Seed = context.Seeded(Seed, uint.CreateTruncating((long)flash)) });
    }
}
