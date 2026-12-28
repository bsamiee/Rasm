using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet.Units;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Grain against the one measured for the stock")][property: Unit(RatioUnit.DecimalFraction), Range(0d, 4d), Usual(0d, 2d)] float Intensity,
    [property: Description("Stock whose crystals the picture is made of")] FilmStock Stock,
    [property: Description("Width of the picture on the film")][property: Range(1e-3d, 0.3d)] UnitsNet.Length FrameWidth,
    [property: Description("0 gives the three layers one grain, 1 each its own")][property: Range(0d, 1d)] float Chroma,
    int Seed) : IEffect<FilmGrain>, IDomains<FilmGrain> {
    public static Seq<DomainRule<FilmGrain>> Domains { get; } = [DomainRule.Of(static (FilmGrain state) => state.Stock, static state => FilmStock.Presets.Offered(state.Stock))];

    public static FilmGrain Default { get; } = new(1f, FilmStock.Vision3_250d, FilmGauge.Super35.PictureWidth, 1f, 0);
    public static FilmGrain Super16 { get; } = Default with { Stock = FilmStock.Vision3_500t, FrameWidth = FilmGauge.Super16.PictureWidth };
    public static FilmGrain Super8 { get; } = Super16 with { FrameWidth = FilmGauge.Super8.PictureWidth };
    public static FilmGrain Silver { get; } = new(1f, FilmStock.TriX400, FilmGauge.Still35.PictureWidth, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 24d)) };

    [Description("Share of the grain fast crystals give shadows, medium ones midtones and slow ones highlights")][Unit(RatioUnit.DecimalFraction), Range(0d, 4d)] public Vector3 Speeds { get; init; } = Vector3.One;
    [Description("Size of the crystals against their stock's")][Range(0d, 10d), Usual(0.5d, 3d)] public float CrystalSize { get; init; } = 1f;
    [Description("How the stock was developed, as a longer development forms more of each crystal")] public FilmDevelopment Development { get; init; } = FilmDevelopment.Default;
    [Description("Grain scan whose normal scores replace drawn crystals")] public Option<string> Scan { get; init; }
    [Description("Width of the scan on the film")][Range(1e-3d, 0.3d)] public UnitsNet.Length ScanWidth { get; init; } = FilmGauge.Super35.PictureWidth;

    public bool Idle => Intensity is 0f || Speeds == Vector3.Zero;

    public EffectNeeds Needs => Clock.Reseeding with { Images = Scan.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        HashSeed seed = context.Seeded(Seed, Clock.At(context).Period);
        return from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame => NormalScores(
                   Picture.Of(frame.As(new PixelContent.Values())), frame.Extent, extent.Width * (ScanWidth / FrameWidth)))).As()
               select Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.PictureGrain(new FilmStage { Stock = Stock, CrystalSize = CrystalSize, Development = Development }, FrameWidth / extent.Width, Intensity * Speeds, Chroma, seed) {
                   Origin = origin,
                   Scan = scores.Map(tile => context.Drawn(Field.Tiled(tile.Scores, tile.Extent.Point(Vector2.One) / extent.ShortSide,
                       -new Vector2(seed.Hashed % (uint)tile.Extent.Width, seed.Use(1u).Hashed % (uint)tile.Extent.Height) / extent.ShortSide, field_sampling.nearest))),
               }));
    }

    private static Fin<(Picture Scores, PixelExtent Extent)> NormalScores(Picture scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(scaled => (Scores: (Picture)new Picture.Filtered(
                scaled == extent ? scan : new Picture.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)),
                new ImageFilter.NormalScores()), Extent: scaled));
}
