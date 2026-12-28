using UnitsNet;

namespace Rasm.Imaging.Color.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DisplayDevice(ColorEncoding Encoding, Luminance Peak, Gamut LimitingGamut) {
    public static DisplayDevice Srgb { get; } = Of(ColorEncoding.Srgb);
    public static DisplayDevice DisplayP3 { get; } = Of(new(Gamut.DisplayP3, Transfer.Gamma.Srgb));
    public static DisplayDevice Rec1886 { get; } = Of(new(Gamut.StandardRgb, Transfer.Gamma.Rec1886));
    public static DisplayDevice Rec2020 { get; } = Of(new(Gamut.Rec2020, Transfer.Gamma.Rec1886), Gamut.DisplayP3);
    public static DisplayDevice Rec2100PqHdr { get; } = Of(new(Gamut.Rec2020, Transfer.Pq.High));
    public static DisplayDevice Rec2100PqSdr { get; } = Of(new(Gamut.Rec2020, Transfer.Pq.Standard), Gamut.StandardRgb);
    public static DisplayDevice Rec2100HlgHdr { get; } = Of(new(Gamut.Rec2020, Transfer.Hlg.High));
    public static DisplayDevice Rec2100HlgSdr { get; } = Of(new(Gamut.Rec2020, Transfer.Hlg.Standard), Gamut.StandardRgb);

    public static Seq<DisplayDevice> Items { get; } = [Srgb, DisplayP3, Rec1886, Rec2020, Rec2100PqHdr, Rec2100PqSdr, Rec2100HlgHdr, Rec2100HlgSdr];

    public static DisplayDevice Of(ColorEncoding encoding, Option<Gamut> limitingGamut = default)
        => new(encoding, Luminance.FromNits(encoding.Transfer.Range.MaxLuminance), limitingGamut.IfNone(encoding.Gamut));

    public Option<ColorTransform> Eetf(Luminance source, float black = 0f, float kneeOffset = 0.5f)
        => Encoding.Transfer is Transfer.Pq signal && (source > Peak || black is not 0f) ? new ColorTransform.Eetf(source, Peak, black, kneeOffset, signal) : None;
}
