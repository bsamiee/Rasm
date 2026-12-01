using System.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AcesRendering {
    private static readonly Configuration Sharpened = new WhitePoint(0.333d, 0.333d) switch {
        var white => new(new RgbConfiguration(new Chromaticity(0.8336d, 0.1735d), new Chromaticity(2.3854d, -1.4659d), new Chromaticity(0.087d, -0.125d), white, identity, identity), new XyzConfiguration(white)),
    };
    private static readonly (Matrix4x4 ToCone, Matrix4x4 FromCone) Reach = Cones(Gamut.Acescg);
    private static readonly Func<(Gamut Limit, Luminance Peak), AcesRendering> Built = memoUnsafe<(Gamut Limit, Luminance Peak), AcesRendering>(static key => new(key.Limit, key.Peak));

    private AcesRendering(Gamut limit, Luminance peak) => (Limit, Peak, (LimitToCone, LimitFromCone)) = (limit, peak, Cones(limit));

    public Gamut Limit { get; }
    public Luminance Peak { get; }
    public static Matrix4x4 ReachToCone => Reach.ToCone;
    public static Matrix4x4 ReachFromCone => Reach.FromCone;
    public Matrix4x4 LimitToCone { get; }
    public Matrix4x4 LimitFromCone { get; }

    public static AcesRendering Of(DisplayDevice device) => Built((device.LimitingGamut, device.Peak));

    private static (Matrix4x4 ToCone, Matrix4x4 FromCone) Cones(Gamut gamut) {
        Configuration own = new(gamut.Rgb, new XyzConfiguration(gamut.Rgb.WhitePoint));
        static Vector3 Converted(Configuration from, Configuration to, Vector3 rgb) =>
            new Unicolour(to, ColourSpace.Xyz, new Unicolour(from, ColourSpace.RgbLinear, rgb.X, rgb.Y, rgb.Z).Xyz.Tuple).RgbLinear.Tuple switch {
                var (red, green, blue) => new((float)red, (float)green, (float)blue),
            };
        Vector3 white = Converted(own, Sharpened, Vector3.One);
        return (Gamut.Columns(rgb => Converted(own, Sharpened, rgb) / white), Gamut.Columns(cone => Converted(Sharpened, own, cone * white)));
    }
}

public sealed partial record ViewTransform {
    public static ViewTransform Aces(DisplayDevice device, bool inverse = false) =>
        (new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), new ColorEncoding(device.LimitingGamut, new Transfer.Linear()), new ColorTransform.Aces(AcesRendering.Of(device), inverse)) switch {
            var (scene, display, rendering) => inverse ? new ViewTransform(display, [rendering], Some(scene)) : new ViewTransform(scene, [rendering], Some(display)),
        };
}
