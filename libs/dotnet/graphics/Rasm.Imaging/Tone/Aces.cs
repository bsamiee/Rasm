using System.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AcesRendering {
    private static readonly Gamut ReachCone = Cone(Gamut.Acescg).ThrowIfFail();

    private AcesRendering(Luminance peak, Gamut limit, Gamut cone) => (Peak, LimitToCone, LimitFromCone) = (peak, limit.MatrixTo(cone), cone.MatrixTo(limit));

    public static Matrix4x4 ReachToCone { get; } = Gamut.Acescg.MatrixTo(ReachCone);
    public static Matrix4x4 ReachFromCone { get; } = ReachCone.MatrixTo(Gamut.Acescg);
    public Luminance Peak { get; }
    public Matrix4x4 LimitToCone { get; }
    public Matrix4x4 LimitFromCone { get; }

    internal static Fin<AcesRendering> Of(DisplayDevice device) =>
        (Fault.Unless((float)device.Peak.Nits.ToDouble() is > 0f and < float.PositiveInfinity, ImagingReason.Range, device.Peak), Cone(device.LimitingGamut))
            .Apply((_, cone) => new AcesRendering(device.Peak, device.LimitingGamut, cone)).As();

    private static Fin<Gamut> Cone(Gamut gamut) => Gamut.Of(new(0.8336d, 0.1735d), new(2.3854d, -1.4659d), new(0.087d, -0.125d), gamut.Rgb.WhitePoint);
}

public sealed partial record ViewTransform {
    public static Fin<ViewTransform> Aces(DisplayDevice device) =>
        AcesRendering.Of(device).Map(rendering => new ViewTransform(
            new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), [new ColorTransform.Aces(rendering)], Some(new ColorEncoding(device.LimitingGamut, new Transfer.Linear()))));
}
