using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Grain against the one measured for the stock")] float Intensity,
    [property: Description("Stock whose crystals the picture is made of")] FilmStock Stock,
    [property: Description("Width of the picture on the film")] Length FrameWidth,
    [property: Description("0 gives the three layers one grain, 1 each its own")][property: Range(0f, 1f)] float Chroma,
    int Seed) : IEffect<FilmGrain>, IDomains<FilmGrain> {
    public static Seq<DomainRule<FilmGrain>> Domains { get; } = [
        DomainRule.Of(static (FilmGrain state) => state.Intensity, static _ => Scale.Percent.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
        DomainRule.Of(static (FilmGrain state) => state.Stock, static _ => toSeq(FilmStock.Items)),
    ];

    public static FilmGrain Default { get; } = new(1f, FilmStock.Vision3Daylight250, FilmFrame.Cinema35.Width, 1f, 0);
    public static FilmGrain Super16 { get; } = Default with { Stock = FilmStock.Vision3Tungsten500, FrameWidth = FilmFrame.Super16.Width };
    public static FilmGrain Super8 { get; } = Default with { Stock = FilmStock.Vision3Tungsten500, FrameWidth = FilmFrame.Super8.Width };
    public static FilmGrain Silver { get; } = Default with { Stock = FilmStock.TriX400, FrameWidth = FilmFrame.Still35.Width, Chroma = 0f };

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 24d)) };

    [Description("Grain scan whose normal scores replace drawn crystals")] public Option<string> Scan { get; init; }
    [Description("Width of the scan on the film")] public Length ScanWidth { get; init; } = FilmFrame.Cinema35.Width;

    public EffectNeeds Needs => Intensity is 0f ? EffectNeeds.None : Clock.Reseeding with { Images = Scan.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Intensity is 0f ? Option<EffectResult>.None
            : from valid in Fault.Unless(Intensity is > 0f and < float.PositiveInfinity && FrameWidth.Millimeters is > 0 and <= 300 && ScanWidth.Millimeters is > 0 and <= 300 && Chroma is >= 0f and <= 1f,
                  ImagingReason.Range, this)
              let seed = HashSeed.Of<FilmGrain>(Seed, Clock.At(context).Period)
              let window = context.Window.Map(static region => region.Origin).IfNone(default(Point))
              let extent = context.Window.Map(static region => region.Extent).IfNone(context.Extent)
              from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame => GrainNoise.NormalScores(
                  PixelPass.Of(frame.As(new PixelContent.Values())), frame.Extent, extent.Width * (ScanWidth / FrameWidth)))).As()
              select Some<EffectResult>(new PixelPass.Positional(input, new PositionalOperation.PictureGrain(Stock, FrameWidth / extent.Width, Intensity, Chroma, seed) {
                  Origin = window,
                  Scan = scores.Map(PixelPass (tile) => context.Field(new ProceduralField.Tiled(tile, Matrix3x2.CreateTranslation(window.X, window.Y), Some(seed)))),
              }));
}

public sealed record FilmPhotograph(FilmProcess Process, FilmFrame Frame) : IEffect<FilmPhotograph>, IDomains<FilmPhotograph> {
    public static Seq<DomainRule<FilmPhotograph>> Domains { get; } = [
        DomainRule.Of(static (FilmPhotograph state) => state.Process.Exposure, static _ => Scale.Free.Within(-8d, 8d) with { Usual = Some((-2d, 4d)) }),
        DomainRule.Of(static (FilmPhotograph state) => state.Process.Camera, static _ => toSeq(FilmStock.Items)),
    ];

    public static FilmPhotograph Default { get; } = new(FilmProcess.Default, FilmFrame.Cinema35);
    public static FilmPhotograph Portrait { get; } = new(FilmProcess.Nostalgia, FilmFrame.Still35);
    public static FilmPhotograph Slide { get; } = new(FilmProcess.Slide, FilmFrame.Still35);
    public static FilmPhotograph NightStreet { get; } = new(FilmProcess.RemovedBacking, FilmFrame.Still35);
    public static FilmPhotograph AuthenticVintage { get; } = new(FilmProcess.Tungsten, FilmFrame.Super16 with { PrintWear = FilmWear.Vintage, Gate = FilmGate.Default });
    public static FilmPhotograph RetroGrainy { get; } = new(FilmProcess.Tungsten with { Negative = FilmDevelopment.Normal with { Push = 2f }, Exposure = -2f }, FilmFrame.Super8);
    public static FilmPhotograph Damaged { get; } = new(FilmProcess.Default, FilmFrame.Cinema35 with { CameraWear = FilmWear.Dusty, PrintWear = FilmWear.Damaged, Gate = FilmGate.Default });

    [Description("Frames each second")][Range(1f, 120f)] public float Rate { get; init; } = 24f;
    [Description("Swing of the exposure from frame to frame in stops")] public float Flicker { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        double time = Clock.At(context).Held.TotalSeconds;
        int index = int.CreateSaturating(double.Floor(double.Max(time, 0d) * Rate)) + Frame.Index;
        FilmFrame frame = Frame with {
            Index = index,
            Flicker = Frame.Flicker + Flicker * HashSeed.Of<FilmPhotograph>(Frame.Seed, uint.CreateSaturating(index)).Swing,
            Gate = Frame.Gate.Map(gate => gate with { Time = (float)time }),
        };
        return Process.Developed(input, frame, context.Working).Map(static picture => Some<EffectResult>(picture));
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

    private bool Silent => this is { Shot: 0f, Read: 0f, Row: 0f } && HotPixels.IsEmpty;

    public EffectNeeds Needs => Silent ? EffectNeeds.None : HotPixels.Timed(Clock) + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Silent ? Option<EffectResult>.None
            : from valid in Fault.Unless(Iso > 0, ImagingReason.Range, Iso)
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
    public static Seq<DomainRule<FilmFlicker>> Domains { get; } = [
        DomainRule.Of(static (FilmFlicker state) => state.Depth, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public Octaves Flutter { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    public EffectNeeds Needs => Depth is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Depth is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Positional(input, new PositionalOperation.FlickerGain(
                Depth, (float)(Clock.At(context).Held.TotalSeconds * Rate), Flutter, HashSeed.Of<FilmFlicker>(Seed))));
}

public sealed record FilmDamage(FilmWear Wear, FilmStock Stock, FilmFrame Frame) : IEffect<FilmDamage>, IDomains<FilmDamage> {
    public static Seq<DomainRule<FilmDamage>> Domains { get; } = [
        DomainRule.Of(static (FilmDamage state) => state.Wear.Amount, static _ => Scale.Percent.Within(0d, 10d) with { Usual = Some((0d, 2d)) }),
        DomainRule.Of(static (FilmDamage state) => state.Stock, static _ => toSeq(FilmStock.Items)),
    ];

    public static FilmDamage Default { get; } = new(new FilmWear([FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion]), FilmStock.Vision2383, FilmFrame.Cinema35);
    public static FilmDamage GateHair { get; } = Default with { Wear = new FilmWear([FilmMarks.Dust, FilmMarks.GateHair with { Density = 0.6f }]) };
    public static FilmDamage Vintage { get; } = Default with { Wear = FilmWear.Vintage };
    public static FilmDamage Damaged { get; } = Default with { Wear = FilmWear.Damaged };

    [Description("Sideways and vertical sway of the gate, and none holds it")]
    public Option<FilmGate> Gate { get; init; } = FilmGate.Default;
    [Description("Frames each second")][Range(1f, 120f)] public float Rate { get; init; } = 24f;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Marked => Wear.Amount > 0f && !Wear.Marks.IsEmpty || Wear.Fading != Vector3.Zero || Wear.Unevenness > 0f;

    public EffectNeeds Needs => Marked || Gate.IsSome ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        double time = Clock.At(context).Held.TotalSeconds;
        FilmFrame frame = Frame with { Index = int.CreateSaturating(double.Floor(double.Max(time, 0d) * Rate)) + Frame.Index };
        PixelExtent extent = context.Window.Map(static window => window.Extent).IfNone(context.Extent);
        return from valid in Fault.Unless(Wear.IsValid && Rate is >= 1f and <= 120f && Frame.Width.Millimeters is > 0 and <= 300, ImagingReason.Range, this)
               from shake in Gate.Traverse(gate => PoseShake.Validated(
                   gate.Rate, new Vector2((float)(gate.Across / frame.Width), (float)(gate.Along / frame.Width)) * ((float)extent.Width / context.Extent.ShortSide), 0f, 1f,
                   NoiseBasis.Perlin.Default.Noise.Octaves, HashSeed.Of<FilmDamage>(Frame.Seed))).As()
               let marks = Marked ? Some(new PositionalOperation.PictureDamage(Stock, Wear, frame, extent) { Origin = context.Window.Map(static window => window.Origin).IfNone(default(Point)) }) : None
               select shake.Map(EffectResult (held) => new EffectResult.Movement(new CoordinateMap.Shaken(
                   held, (float)time, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))) {
                   Finish = marks.Map<Func<PixelPass, Fin<PixelPass>>>(static operation => warped => new PixelPass.Positional(warped, operation)),
               }) || marks.Map(EffectResult (operation) => new PixelPass.Positional(input, operation));
    }
}
