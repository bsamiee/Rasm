using System.IO.Hashing;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorMetadata(
    ColorEncoding Encoding,
    AlphaMode Alpha = AlphaMode.Premultiplied,
    float EdrHeadroom = 1f,
    Option<float> ContentAverageLightLevel = default,
    Option<float> MasteringPeakNits = default) {
    public static ColorMetadata LinearSrgb { get; } = new(new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));
    public static ColorMetadata Srgb { get; } = new(ColorEncoding.Srgb, AlphaMode.Straight);
    public static ColorMetadata LinearDisplayP3 { get; } = new(new ColorEncoding(Gamut.DisplayP3, new Transfer.Linear()));
    public static ColorMetadata DisplayP3 { get; } = new(new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Srgb), AlphaMode.Straight);
    public static ColorMetadata LinearRec2020 { get; } = new(new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()));
    public static ColorMetadata Acescg { get; } = new(new ColorEncoding(Gamut.Acescg, new Transfer.Linear()));
    public static ColorMetadata HdrPq { get; } = new(new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High), AlphaMode.Premultiplied, EdrHeadroom: 10f, MasteringPeakNits: Some(1000f));
    public static ColorMetadata HdrHlg { get; } = new(new ColorEncoding(Gamut.Rec2020, Transfer.Hlg.High), AlphaMode.Premultiplied, EdrHeadroom: 5f, MasteringPeakNits: Some(1000f));
    public static ColorMetadata Data { get; } = new(new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()), AlphaMode.None);

    public static Fin<ColorMetadata> Validated(
        ColorEncoding encoding,
        AlphaMode alpha = AlphaMode.Premultiplied,
        float edrHeadroom = 1f,
        Option<float> contentAverageLightLevel = default,
        Option<float> masteringPeakNits = default)
        => Fault.Unless(
                edrHeadroom is >= 1f and < float.PositiveInfinity
                && contentAverageLightLevel.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
                && masteringPeakNits.ForAll(static value => value is > 0f and < float.PositiveInfinity),
                ImagingReason.Range, (edrHeadroom, contentAverageLightLevel, masteringPeakNits))
            .Map(_ => new ColorMetadata(encoding, alpha, edrHeadroom, contentAverageLightLevel, masteringPeakNits));

    public static ColorMetadata FromContent(PixelContent content)
        => content switch {
            PixelContent.Values => Data,
            PixelContent.Colors colors => new(colors.Stated.IfNone(LinearSrgb.Encoding), colors.Alpha.ToAlphaMode()),
        };

    public PixelContent ToContent()
        => Alpha is AlphaMode.None
            ? new PixelContent.Values()
            : new PixelContent.Colors(Alpha.ToConvention(), Some(Encoding));

    public void AppendDigest(XxHash128 hash) {
        Encoding.AppendDigest(hash);
        hash.EnumValue(Alpha).Single(EdrHeadroom)
            .Optional(ContentAverageLightLevel, static (h, v) => h.Single(v))
            .Optional(MasteringPeakNits, static (h, v) => h.Single(v));
    }
}
