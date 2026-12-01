using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class DenoisePasses {
    public static readonly DenoisePasses Beauty = new("none", []);
    public static readonly DenoisePasses Albedo = new("albedo", [GuideRole.Albedo]);
    public static readonly DenoisePasses AlbedoNormal = new("albedo-normal", [GuideRole.Albedo, GuideRole.Normal]);

    public Seq<GuideRole> Roles { get; }
}

[SmartEnum<string>]
internal sealed partial class GuidePrefilter {
    public static readonly GuidePrefilter Off = new("off", static (guides, _) => guides with { Clean = true });
    public static readonly GuidePrefilter Fast = new("fast", static (guides, _) => guides);
    public static readonly GuidePrefilter Accurate = new("accurate", static (guides, quality) => guides.Prefiltered(quality));

    [UseDelegateFromConstructor]
    public partial DenoiseGuides Cleaned(DenoiseGuides guides, DenoiseQuality quality);
}

internal sealed record Denoise(
    DenoisePasses Guides, GuidePrefilter Prefilter,
    [property: JsonConverter(typeof(JsonNumberEnumConverter<DenoiseQuality>))] DenoiseQuality Quality) : IPixelStage<Denoise> {
    public static Denoise Default { get; } = new(DenoisePasses.AlbedoNormal, GuidePrefilter.Accurate, DenoiseQuality.High);

    static Seq<GuideRole> IPixelStage<Denoise>.Guides(Denoise state) => state.Guides.Roles;

    public static Fin<Option<PixelPass>> Pass(Denoise state, PixelPass input, PassContext context) =>
        context.Rendering ? None
            : Some<PixelPass>(new PixelPass.Denoised(input,
                state.Guides.Roles.Find(static role => role == GuideRole.Albedo).Bind(context.Guide).Map(albedo => state.Prefilter.Cleaned(
                    new DenoiseGuides(albedo, state.Guides.Roles.Find(static role => role == GuideRole.Normal).Bind(context.Guide), Clean: false), state.Quality)),
                new DenoiseFilter.Beauty(), state.Quality));
}

internal sealed record Clarity(float Highlights, float Shadows, float Detail) : IPixelStage<Clarity> {
    public static Clarity Default { get; } = new(1f, 1f, 1f);

    public static Fin<Option<PixelPass>> Pass(Clarity state, PixelPass input, PassContext context) =>
        state == Default ? None
            : Some<PixelPass>(new PixelPass.Filtered(input, new ImageFilter.LocalTone(
                state.Highlights, state.Shadows, state.Detail, 64d / ReferenceFrame.Height * context.Extent.ShortSide,
                0.5d * ReferenceFrame.GreaterSide / 6d * context.Extent.ShortSide, context.Working)));
}

internal sealed record FilmGrain(
    float Intensity, ShortSideLength Size, float Chroma, int Seed, Timing Timing, Hold Hold, float Shadows, float Midtones, float Highlights,
    float ShadowEdge, float MidtoneSpan, float HighlightSpan, Option<string> Scan, ShortSideLength ScanSpan) : IPixelStage<FilmGrain> {
    private static readonly LatestFile<PixelFrame> Scans = new(static path => ImageFile.Read(path).Map(static read => read.Frame));

    public static FilmGrain Default { get; } = new(
        0f, ShortSideLength.Create(1f / ReferenceFrame.Height), 0f, 0, Timing.Default, Hold.MinValue, 1f, 1f, 1f, 0.09f, 0.5f - 0.09f, 1f - 0.5f, None,
        ShortSideLength.Create(ReferenceFrame.GreaterSide));

    public static Fin<Option<PixelPass>> Pass(FilmGrain state, PixelPass input, PassContext context) =>
        state.Intensity is 0f || state is { Shadows: 0f, Midtones: 0f, Highlights: 0f } ? Option<PixelPass>.None
            : from scores in state.Scan.Traverse(scan =>
                  from frame in Scans.Read(scan).RunSafe()
                  from ranked in GrainNoise.NormalScores(new PixelPass.Data(new ImageSource.Frame(frame)), frame.Size, state.ScanSpan.Pixels(context.Extent))
                  select ranked).As()
              let seed = new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 0u)
              let draw = scores.Match<(ProceduralField Field, double Sigma)>(
                  Some: tile => (new ProceduralField.Tiled(tile, Some(seed)), 0d),
                  None: () => (new ProceduralField.Normals(seed, None), state.Size.Pixels(context.Extent)))
              from grained in GrainNoise.Multiplied(input, new PixelPass.Generated(context.Extent, draw.Field), draw.Sigma, state.Intensity, state.Chroma,
                  new GrainBands(state.Shadows, state.Midtones, state.Highlights, state.ShadowEdge, state.MidtoneSpan, state.HighlightSpan, (float)context.Exposure), context.Working)
              select Some(grained);
}

internal sealed record SensorNoise(float Shot, float Read, float Chroma, int Seed, Timing Timing, Hold Hold) : IPixelStage<SensorNoise> {
    public static SensorNoise Default { get; } = new(0.1875f * 0.25f * MathF.Sqrt(Metering.MiddleGray), 0f, 0f, 0, Timing.Default, Hold.MinValue);

    public static Fin<Option<PixelPass>> Pass(SensorNoise state, PixelPass input, PassContext context) =>
        state is { Shot: 0f, Read: 0f } ? None
            : Some(GrainNoise.Photon(input, state.Shot, state.Read, state.Chroma, context.Exposure, context.Working,
                new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 1u)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LatestFile<T>(Func<string, IO<T>> read) where T : notnull {
    private readonly Atom<Option<(string Path, DateTime Written, T Value)>> latest = Atom(Option<(string Path, DateTime Written, T Value)>.None);

    public IO<T> Read(string path) =>
        from written in IO.lift(() => File.GetLastWriteTimeUtc(path))
        from value in latest.Value.Filter(kept => string.Equals(kept.Path, path, StringComparison.Ordinal) && kept.Written == written).Match(
            Some: static kept => IO.pure(kept.Value),
            None: () => from fresh in read(path)
                        from _ in IO.lift(() => latest.Swap(_ => Some((path, written, fresh))))
                        select fresh)
        select value;
}
