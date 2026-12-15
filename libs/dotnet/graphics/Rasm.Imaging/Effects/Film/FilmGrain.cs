using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Film;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Deviation of the grain each light is multiplied by")] float Intensity,
    [property: Description("Deviation of the blur that sizes drawn grain")] ShortSideLength Size,
    [property: Description("0 draws one grain for every channel, 1 its own grain per channel"), Range(0f, 1f)] float Chroma,
    int Seed,
    [property: Description("Weight of grain in shadows")] float Shadows,
    [property: Description("Weight of grain in midtones")] float Midtones,
    [property: Description("Weight of grain in highlights")] float Highlights,
    [property: Description("Exposed light over which shadow grain gives way to midtone grain")] float ShadowEdge,
    [property: Description("Exposed light past the shadow edge that midtone grain holds alone")] float MidtoneSpan,
    [property: Description("Exposed light over which midtone grain gives way to highlight grain")] float HighlightSpan,
    [property: Description("Grain scan whose normal scores replace drawn grain")] Option<string> Scan,
    [property: Description("Width a grain scan spans across a picture")] ShortSideLength ScanSpan) : IEffect<FilmGrain> {
    public static FilmGrain Default { get; } = new(
        0f, ShortSideLength.Of(1d, PixelExtent.Reference), 0f, 0, 1f, 1f, 1f, 0.09f, 0.41f, 0.5f, None, ShortSideLength.Of(PixelExtent.Reference.Width, PixelExtent.Reference));

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Grainless => Intensity is 0f || this is { Shadows: 0f, Midtones: 0f, Highlights: 0f };

    public EffectNeeds Needs => Grainless ? EffectNeeds.None : Clock.Needs + new EffectNeeds { Images = Scan.ToSeq() };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Grainless ? Option<PixelPass>.None
            : from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame =>
                  GrainNoise.NormalScores(PixelPass.Of(frame.As(new PixelContent.Values())), frame.Extent, ScanSpan.Pixels(context.Extent)))).As()
              let seed = HashSeed.Of(NoiseStream.FilmGrain, Seed, Hold.Period(Clock.At(context)))
              let draw = scores
                  .Map<(ProceduralField Field, double Sigma)>(tile => (new ProceduralField.Tiled(tile, Matrix3x2.Identity, Some(seed)), 0d))
                  .IfNone(() => (new ProceduralField.Normals(seed, None), Size.Pixels(context.Extent)))
              from grained in GrainNoise.Multiplied(
                  input, new PixelPass.Generated(context.Extent, draw.Field), draw.Sigma, Intensity, Chroma,
                  new GrainBands(Shadows, Midtones, Highlights, ShadowEdge, MidtoneSpan, HighlightSpan, (float)context.Exposure), context.Working)
              select Some(grained);
}
