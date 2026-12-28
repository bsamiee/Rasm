using System.Runtime.Versioning;
using CoreGraphics;
using Foundation;

namespace Rasm.Imaging.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleColorSpaces {
    private static IO<CGColorSpace> Named(NSString name)
        => use(IO.lift(() => CGColorSpace.CreateWithName(name)).Bind(space => IO.lift(Optional(space).ToFin(Fault.Of(ImagingReason.Unsupported, name)))));

    internal static IO<CGColorSpace> Of(ColorEncoding encoding)
        => (encoding.Gamut, encoding.Transfer) switch {
            (var gamut, Transfer.Linear) when gamut == Gamut.StandardRgb => Named(CGColorSpaceNames.ExtendedLinearSrgb),
            (var gamut, Transfer.Linear) when gamut == Gamut.DisplayP3 => Named(CGColorSpaceNames.ExtendedLinearDisplayP3),
            (var gamut, Transfer.Linear) when gamut == Gamut.Rec2020 => Named(CGColorSpaceNames.ExtendedLinearItur_2020),
            (var gamut, Transfer.Pq pq) when pq == Transfer.Pq.High && gamut == Gamut.Rec2020 => Named(CGColorSpaceNames.Itur_2100_PQ),
            (var gamut, Transfer.Hlg hlg) when hlg == Transfer.Hlg.High && gamut == Gamut.Rec2020 => Named(CGColorSpaceNames.Itur_2100_Hlg),
            (var gamut, Transfer.Pq pq) when pq == Transfer.Pq.High && gamut == Gamut.DisplayP3 => Named(CGColorSpaceNames.DisplayP3_PQ),
            (var gamut, Transfer.Hlg hlg) when hlg == Transfer.Hlg.High && gamut == Gamut.DisplayP3 => Named(CGColorSpaceNames.DisplayP3_Hlg),
            (var gamut, var transfer) when transfer == Transfer.Gamma.Srgb && gamut == Gamut.StandardRgb => Named(CGColorSpaceNames.ExtendedSrgb),
            (var gamut, var transfer) when transfer == Transfer.Gamma.Srgb && gamut == Gamut.DisplayP3 => Named(CGColorSpaceNames.ExtendedDisplayP3),
            (var gamut, Transfer.Gamma transfer) when transfer.Equals(Transfer.Gamma.Rec709) && gamut == Gamut.Rec2020 => Named(CGColorSpaceNames.ExtendedItur_2020),
            (_, Transfer.Linear or Transfer.Gamma) => use(IO.lift(() => encoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, encoding)).Bind(profile => {
                using NSData data = NSData.FromArray(profile.ToByteArray());
                return Optional(CGColorSpace.CreateIccData(data)).ToFin(Fault.Of(ImagingReason.Unsupported, encoding));
            }))),
            (_, Transfer.Pq or Transfer.Hlg or Transfer.Log) => IO.fail<CGColorSpace>(Fault.Of(ImagingReason.Unsupported, encoding)),
        };
}
