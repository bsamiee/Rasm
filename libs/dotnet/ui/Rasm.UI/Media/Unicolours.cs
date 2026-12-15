using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Unicolours {
    extension(Unicolour colour) {
        internal SKColorF ToSKColorF() {
            Rgb standard = (colour.Configuration == Configuration.Default ? colour : colour.ConvertToConfiguration(Configuration.Default)).Rgb;
            return new((float)standard.R, (float)standard.G, (float)standard.B, (float)colour.Alpha.A);
        }

        internal SKColorF Mapped(Configuration gamut) => colour.ConvertToConfiguration(gamut).MapToRgbGamut().ToSKColorF();
    }
}
