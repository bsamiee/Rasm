using System.Runtime.Versioning;
using CoreGraphics;
using Foundation;

namespace Rasm.Imaging.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleColorSpaces {
    private static readonly HashMap<ColorEncoding, Func<NSString>> s_names = [
        (ColorEncoding.LinearSrgb, static () => CGColorSpaceNames.ExtendedLinearSrgb),
        (ColorEncoding.Linear(Gamut.DisplayP3), static () => CGColorSpaceNames.ExtendedLinearDisplayP3),
        (ColorEncoding.Linear(Gamut.Rec2020), static () => CGColorSpaceNames.ExtendedLinearItur_2020),
        (new(Gamut.Rec2020, Transfer.Pq.High), static () => CGColorSpaceNames.Itur_2100_PQ),
        (new(Gamut.Rec2020, Transfer.Hlg.High), static () => CGColorSpaceNames.Itur_2100_Hlg),
        (new(Gamut.DisplayP3, Transfer.Pq.High), static () => CGColorSpaceNames.DisplayP3_PQ),
        (new(Gamut.DisplayP3, Transfer.Hlg.High), static () => CGColorSpaceNames.DisplayP3_Hlg),
        (ColorEncoding.Srgb, static () => CGColorSpaceNames.ExtendedSrgb),
        (new(Gamut.DisplayP3, Transfer.Gamma.Srgb), static () => CGColorSpaceNames.ExtendedDisplayP3),
        (new(Gamut.Rec2020, Transfer.Gamma.Rec709), static () => CGColorSpaceNames.ExtendedItur_2020),
    ];

    internal static IO<CGColorSpace> Of(ColorEncoding encoding)
        => use(IO.lift(() => s_names.Find(encoding).Map(static name => name()).Match(
            Some: static name => Optional(CGColorSpace.CreateWithName(name)).ToFin(Fault.Of(ImagingReason.Unsupported, name)),
            None: () => encoding.Icc().Bind(static profile => {
                using NSData data = NSData.FromArray(profile.ToByteArray());
                return Optional(CGColorSpace.CreateIccData(data));
            }).ToFin(Fault.Of(ImagingReason.Unsupported, encoding)))));
}
