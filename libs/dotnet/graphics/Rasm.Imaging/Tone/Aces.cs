using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Imaging.Color;
using UnitsNet;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AcesRendering {
    private static readonly ConditionalWeakTable<Gamut, Fin<Gamut>> s_cones = [];
    private static readonly Gamut s_reachCone = Cone(Gamut.Acescg).ThrowIfFail();

    private AcesRendering(Luminance peak, Gamut limit, Gamut cone) => (Peak, LimitToCone, LimitFromCone) = (peak, limit.MatrixTo(cone), cone.MatrixTo(limit));

    public static Matrix4x4 ReachToCone { get; } = Gamut.Acescg.MatrixTo(s_reachCone);
    public static Matrix4x4 ReachFromCone { get; } = s_reachCone.MatrixTo(Gamut.Acescg);
    public Luminance Peak { get; }
    public Matrix4x4 LimitToCone { get; }
    public Matrix4x4 LimitFromCone { get; }

    internal static Fin<AcesRendering> Of(DisplayDevice device)
        => (Fault.Unless(device.Peak.Nits.ToDouble() is >= 100d and <= 10_000d, ImagingReason.Range, device.Peak), s_cones.GetOrAdd(device.LimitingGamut, Cone))
            .Apply((_, cone) => new AcesRendering(device.Peak, device.LimitingGamut, cone)).As();

    private static Fin<Gamut> Cone(Gamut gamut) => Gamut.Of(new(0.8336d, 0.1735d), new(2.3854d, -1.4659d), new(0.087d, -0.125d), gamut.Configuration.Rgb.WhitePoint);
}
