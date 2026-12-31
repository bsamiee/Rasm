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
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0d, 4d)][property: Usual(0d, 2d)] float Intensity,
    FilmStock Stock,
    FilmGauge Gauge,
    [property: Range(0d, 1d)] float Chroma,
    int Seed) : IEffect<FilmGrain> {
    public static FilmGrain Default { get; } = new(1f, FilmStock.Vision3_250d, FilmGauge.Super35, 1f, 0);
    public static FilmGrain Super16 { get; } = Default with { Stock = FilmStock.Vision3_500t, Gauge = FilmGauge.Super16 };
    public static FilmGrain Super8 { get; } = Super16 with { Gauge = FilmGauge.Super8 };
    public static FilmGrain Silver { get; } = new(1f, FilmStock.TriX400, FilmGauge.Still35, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Unit(RatioUnit.DecimalFraction)][Range(0d, 4d)] public Vector3 Speeds { get; init; } = Vector3.One;

    [Range(0d, 10d)][Usual(0.5d, 3d)] public float CrystalSize { get; init; } = 1f;

    public FilmDevelopment Development { get; init; } = FilmDevelopment.Default;
    public Option<string> Scan { get; init; }

    [Range(1e-3d, 0.3d)] public UnitsNet.Length ScanWidth { get; init; } = FilmGauge.Super35.PictureWidth;

    public bool Idle => Intensity is 0f || Speeds == Vector3.Zero;
    public EffectNeeds Needs => (Gauge.Runs ? Clock.Needs : EffectNeeds.None) with { Images = Scan.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = (context.Canvas, context.Origin);
        HashSeed seed = context.Seeded(Seed, unchecked((uint)Gauge.Shown(Clock.At(context).Held)));
        return from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame => NormalScores(
                   Picture.Of(frame.As(new PixelContent.Values())), frame.Extent, extent.Width * (ScanWidth / Gauge.PictureWidth)))).As()
               select Some<EffectResult>(new Picture.Positional(input, new PictureGrain(new FilmStage { Stock = Stock, CrystalSize = CrystalSize, Development = Development }, Gauge.PictureWidth / extent.Width, Intensity * Speeds, Chroma, seed) {
                   Origin = origin,
                   Scan = scores.Map(tile => context.Drawn(Field.Tiled(tile.Scores, tile.Extent.Point(Vector2.One) / extent.ShortSide,
                       -new Vector2(seed.Hashed % (uint)tile.Extent.Width, seed.Use(1u).Hashed % (uint)tile.Extent.Height) / extent.ShortSide, Sampling.Nearest))),
               }));
    }

    private static Fin<(Picture Scores, PixelExtent Extent)> NormalScores(Picture scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(scaled => (Scores: (Picture)new Picture.Filtered(
                scaled == extent ? scan : new Picture.Filtered(scan, new ImageFilter.Scale(scaled, Resampling.Lanczos, Resampling.Linear)),
                new ImageFilter.NormalScores()), Extent: scaled));
}

public sealed record PictureGrain(FilmStage Stage, UnitsNet.Length Pixel, Vector3 Amount, float Chroma, HashSeed Seed) : PositionalOperation {
    public Option<Picture> Scan { get; init; }
    public Point Origin { get; init; }
}
