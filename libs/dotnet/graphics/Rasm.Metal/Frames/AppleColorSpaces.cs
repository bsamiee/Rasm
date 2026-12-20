using CoreGraphics;
using Foundation;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AppleColorSpaces {
    internal static HeldResource<CGColorSpace> LinearSrgb { get; } = new(Named(CGColorSpaceNames.ExtendedLinearSrgb));
    internal static HeldResource<CGColorSpace> Srgb { get; } = new(Named(CGColorSpaceNames.ExtendedSrgb));

    internal static Func<Fin<CGColorSpace>> Named(NSString name)
        => () => Optional(CGColorSpace.CreateWithName(name)).ToFin(Fault.Of(ImagingReason.Unsupported, name));

    internal static Func<Fin<CGColorSpace>> Opened(ColorEncoding encoding)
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
            (_, Transfer.Linear or Transfer.Gamma) => () => encoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, encoding)).Bind(profile => {
                using NSData data = NSData.FromArray(profile.ToByteArray());
                return Optional(CGColorSpace.CreateIccData(data)).ToFin(Fault.Of(ImagingReason.Unsupported, encoding));
            }),
            (_, Transfer.Pq or Transfer.Hlg or Transfer.AcesCc or Transfer.Log) => () => Fault.Of(ImagingReason.Unsupported, encoding),
        };
}
