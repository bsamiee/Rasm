using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Grain against the one measured for the stock")][property: Unit(RatioUnit.DecimalFraction), Range(0d, 4d), Usual(0d, 2d)] float Intensity,
    [property: Description("Stock whose crystals the picture is made of")] FilmStock Stock,
    [property: Description("Width of the picture on the film")][property: Range(1e-3d, 0.3d)] UnitsNet.Length FrameWidth,
    [property: Description("0 gives the three layers one grain, 1 each its own")][property: Range(0d, 1d)] float Chroma,
    int Seed) : IEffect<FilmGrain> {
    public static FilmGrain Default { get; } = new(1f, FilmStock.Vision3Daylight250, FilmFrame.Cinema35.Width, 1f, 0);
    public static FilmGrain Super16 { get; } = Default with { Stock = FilmStock.Vision3Tungsten500, FrameWidth = FilmFrame.Super16.Width };
    public static FilmGrain Super8 { get; } = Super16 with { FrameWidth = FilmFrame.Super8.Width };
    public static FilmGrain Silver { get; } = new(1f, FilmStock.TriX400, FilmFrame.Still35.Width, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 24d)) };

    [Description("Share of the grain fast crystals give shadows, medium ones midtones and slow ones highlights")][Unit(RatioUnit.DecimalFraction), Range(0d, 4d)] public Vector3 Speeds { get; init; } = Vector3.One;
    [Description("Grain scan whose normal scores replace drawn crystals")] public Option<string> Scan { get; init; }
    [Description("Width of the scan on the film")][Range(1e-3d, 0.3d)] public UnitsNet.Length ScanWidth { get; init; } = FilmFrame.Cinema35.Width;

    public bool Idle => Intensity is 0f || Speeds == Vector3.Zero;

    public EffectNeeds Needs => Clock.Reseeding with { Images = Scan.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        HashSeed seed = context.Seeded(Seed, Clock.At(context).Period);
        return from valid in FilmLimits.Admitted(this)
               from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame => GrainNoise.NormalScores(
                   Picture.Of(frame.As(new PixelContent.Values())), frame.Extent, extent.Width * (ScanWidth / FrameWidth)))).As()
               select Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.PictureGrain(Stock, FrameWidth / extent.Width, Intensity * Speeds, Chroma, seed) {
                   Origin = origin,
                   Scan = scores.Map(tile => context.Field(new ProceduralField.Tiled(tile, Matrix3x2.CreateTranslation(origin.X, origin.Y), Some(seed)))),
               }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GrainNoise {
    internal static Fin<Picture> NormalScores(Picture scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(Picture (scaled) => new Picture.Filtered(
                scaled == extent ? scan : new Picture.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)),
                new ImageFilter.NormalScores()));
}
