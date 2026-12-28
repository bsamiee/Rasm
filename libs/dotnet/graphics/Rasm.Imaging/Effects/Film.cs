using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Grain against the one measured for the stock")] float Intensity,
    [property: Description("Stock whose crystals the picture is made of")] FilmStock Stock,
    [property: Description("Width of the picture on the film")][property: Range(1e-3d, 0.3d)] UnitsNet.Length FrameWidth,
    [property: Description("0 gives the three layers one grain, 1 each its own")][property: Range(0d, 1d)] float Chroma,
    int Seed) : IEffect<FilmGrain>, IDomains<FilmGrain> {
    public static Seq<DomainRule<FilmGrain>> Domains { get; } = [
        DomainRule.Of(static (FilmGrain state) => state.Intensity, static _ => Scale.Percent.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
        .. DomainRule.Each(static (FilmGrain state) => state.Speeds, static _ => Scale.Percent.Within(0d, 4d), static speed => speed.X, static speed => speed.Y, static speed => speed.Z),
    ];

    public static FilmGrain Default { get; } = new(1f, FilmStock.Vision3Daylight250, FilmFrame.Cinema35.Width, 1f, 0);
    public static FilmGrain Super16 { get; } = Default with { Stock = FilmStock.Vision3Tungsten500, FrameWidth = FilmFrame.Super16.Width };
    public static FilmGrain Super8 { get; } = Super16 with { FrameWidth = FilmFrame.Super8.Width };
    public static FilmGrain Silver { get; } = new(1f, FilmStock.TriX400, FilmFrame.Still35.Width, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 24d)) };

    [Description("Share of the grain fast crystals give shadows, medium ones midtones and slow ones highlights")] public Vector3 Speeds { get; init; } = Vector3.One;
    [Description("Grain scan whose normal scores replace drawn crystals")] public Option<string> Scan { get; init; }
    [Description("Width of the scan on the film")][Range(1e-3d, 0.3d)] public UnitsNet.Length ScanWidth { get; init; } = FilmFrame.Cinema35.Width;

    public bool Idle => Intensity is 0f || Speeds == Vector3.Zero;

    public EffectNeeds Needs => Clock.Reseeding with { Images = Scan.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        HashSeed seed = HashSeed.Of<FilmGrain>(Seed, Clock.At(context).Period);
        return from valid in FilmLimits.Admitted(this)
               from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame => GrainNoise.NormalScores(
                   Picture.Of(frame.As(new PixelContent.Values())), frame.Extent, extent.Width * (ScanWidth / FrameWidth)))).As()
               select Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.PictureGrain(Stock, FrameWidth / extent.Width, Intensity * Speeds, Chroma, seed) {
                   Origin = origin,
                   Scan = scores.Map(tile => context.Field(new ProceduralField.Tiled(tile, Matrix3x2.CreateTranslation(origin.X, origin.Y), Some(seed)))),
               }));
    }
}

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
        return Process.Developed(context.Decoded(input), extent, Frame.At(Clock.At(context).Held), context.Working, origin).Map(picture => Some<EffectResult>(context.Encoded(picture)));
    }

    public EffectContext After(float mix, EffectContext context) => context with { DisplayReferred = true };
}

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
           from hot in context.Scattered<SensorNoise>(input, HotPixels with { Seed = Seed ^ HotPixels.Seed }, sample.Time)
           from pass in GrainNoise.Photon(input, Shot, Read, Chroma, context.Exposure - double.Log2((double)Iso / Default.Iso), context.Working,
               HashSeed.Of<SensorNoise>(Seed, sample.Period), Size, Row, hot, HotResponse, context.Window)
           select Some<EffectResult>(pass);
}

public sealed record FilmFlicker(
    [property: Description("Exposure swing in stops")] float Depth = 0.03f,
    [property: Description("Flicker changes per second")] float Rate = 12f,
    int Seed = 0) : IEffect<FilmFlicker>, IDomains<FilmFlicker> {
    private static readonly PixelExtent s_lamp = PixelExtent.Validated(1, 1).ThrowIfFail();

    public static Seq<DomainRule<FilmFlicker>> Domains { get; } = [
        DomainRule.Of(static (FilmFlicker state) => state.Depth, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public Octaves Flutter { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    public bool Idle => Depth is 0f;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.FlickerGain(new Picture.Generated(
            s_lamp, new ProceduralField.FlickerStops(Depth, (float)(Clock.At(context).Held.TotalSeconds * Rate), Flutter, HashSeed.Of<FilmFlicker>(Seed))))));
}

public sealed record FilmDamage(FilmWear Wear, FilmStock Stock, FilmFrame Frame) : IEffect<FilmDamage> {
    public static FilmDamage Default { get; } = new(FilmWear.Default, FilmStock.Vision2383, FilmFrame.Cinema35 with { Gate = FilmGate.Default });
    public static FilmDamage GateHair { get; } = Default with { Wear = FilmWear.GateHair };
    public static FilmDamage Vintage { get; } = Default with { Wear = FilmWear.Vintage };
    public static FilmDamage Damaged { get; } = Default with { Wear = FilmWear.Damaged };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Seq<FilmWear> Worn => Wear.Cons(Frame.Wear).Filter(static wear => wear.OnStrip().IsSome || wear.InGate().IsSome);

    public bool Idle => Frame.Gate.IsNone && Worn.IsEmpty;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        return from frame in Frame.At(Clock.At(context).Held).Admitted()
               from wear in Worn.Traverse(static held => held.Admitted()).As()
               select Some<EffectResult>(context.Encoded(frame.Shown(context.Decoded(input), wear, Stock, extent, origin)));
    }
}
