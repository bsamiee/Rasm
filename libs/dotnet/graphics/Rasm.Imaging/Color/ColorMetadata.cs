using System.IO.Hashing;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorMetadata {
    private ColorMetadata(PixelContent content, float edrHeadroom = 1f,
        Option<float> contentAverageLightLevel = default, Option<float> masteringPeakNits = default)
        => (Content, EdrHeadroom, ContentAverageLightLevel, MasteringPeakNits) = (content, edrHeadroom, contentAverageLightLevel, masteringPeakNits);

    public PixelContent Content { get; }
    public ColorEncoding Encoding => Content.Encoding.IfNone(s_linearSrgb);
    public float EdrHeadroom { get; }
    public Option<float> ContentAverageLightLevel { get; }
    public Option<float> MasteringPeakNits { get; }

    private static readonly ColorEncoding s_linearSrgb = ColorEncoding.Linear(Gamut.StandardRgb);

    public static ColorMetadata LinearSrgb { get; } = new(new PixelContent.Colors(AlphaConvention.Associated, s_linearSrgb));
    public static ColorMetadata Srgb { get; } = Display(Gamut.StandardRgb);
    public static ColorMetadata LinearDisplayP3 { get; } = Linear(Gamut.DisplayP3);
    public static ColorMetadata DisplayP3 { get; } = Display(Gamut.DisplayP3);
    public static ColorMetadata LinearRec2020 { get; } = Linear(Gamut.Rec2020);
    public static ColorMetadata Acescg { get; } = Linear(Gamut.Acescg);
    public static ColorMetadata HdrPq { get; } = High(Transfer.Pq.High);
    public static ColorMetadata HdrHlg { get; } = High(Transfer.Hlg.High);
    public static ColorMetadata Data { get; } = new(new PixelContent.Values());

    private static ColorMetadata Linear(Gamut gamut) => new(new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(gamut)));

    private static ColorMetadata Display(Gamut gamut) => new(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb with { Gamut = gamut }));

    private static ColorMetadata High(Transfer transfer)
        => new(new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(Gamut.Rec2020, transfer)),
            edrHeadroom: (float)(transfer.Range.MaxLuminance / transfer.Range.WhiteLuminance),
            masteringPeakNits: Some((float)transfer.Range.MaxLuminance));

    public static Fin<ColorMetadata> Validated(
        PixelContent content,
        float edrHeadroom = 1f,
        Option<float> contentAverageLightLevel = default,
        Option<float> masteringPeakNits = default)
        => Fault.Unless(
                edrHeadroom is >= 1f and < float.PositiveInfinity
                && contentAverageLightLevel.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
                && masteringPeakNits.ForAll(static value => value is > 0f and < float.PositiveInfinity),
                ImagingReason.Range, (edrHeadroom, contentAverageLightLevel, masteringPeakNits))
            .Map(_ => new ColorMetadata(content, edrHeadroom, contentAverageLightLevel, masteringPeakNits));

    public static ColorMetadata FromContent(PixelContent content) => content is PixelContent.Values ? Data : new(content);

    public void AppendDigest(XxHash128 hash)
        => hash.Optional(Content is PixelContent.Colors colors ? Some(colors) : None, static (digest, color) =>
                digest.Text(color.Alpha.Key).Optional(color.Stated, static (current, encoding) => encoding.AppendDigest(current)))
            .Single(EdrHeadroom)
            .Optional(ContentAverageLightLevel, static (h, v) => h.Single(v))
            .Optional(MasteringPeakNits, static (h, v) => h.Single(v));
}
