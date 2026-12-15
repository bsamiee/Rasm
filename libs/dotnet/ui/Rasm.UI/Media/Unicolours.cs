using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Unicolours {
    extension(Unicolour colour) {
        internal SKColorF ToSKColorF() => Floated((colour.Configuration == Configuration.Default ? colour : colour.ConvertToConfiguration(Configuration.Default)).Rgb, colour.Alpha.A);

        internal Unicolour Over(Unicolour ground) => Composited(colour, ground, double.Lerp(ground.Alpha.A, 1d, colour.Alpha.A));

        internal SKColorF Mapped(Configuration gamut) => colour.ConvertToConfiguration(gamut).MapToRgbGamut().ToSKColorF();
    }

    private static SKColorF Floated(Rgb standard, double alpha) => new((float)standard.R, (float)standard.G, (float)standard.B, (float)alpha);

    private static Unicolour Composited(Unicolour colour, Unicolour ground, double alpha)
        => new(colour.Configuration, ColourSpace.Rgb, colour.Mix(ground, ColourSpace.Rgb, alpha switch {
            > 0d => 1d - colour.Alpha.A / alpha,
            _ => 0d,
        }, premultiplyAlpha: false).Rgb.Tuple, alpha);
}
