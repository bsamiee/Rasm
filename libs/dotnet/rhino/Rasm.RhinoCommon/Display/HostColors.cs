using Rhino.Display;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Display;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostColors {
    extension(Color4f color) {
        public Unicolour ToUnicolour() => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);
    }

    extension(Unicolour color) {
        public Color4f ToColor4f() => new((float)color.Rgb.R, (float)color.Rgb.G, (float)color.Rgb.B, (float)color.Alpha.A);
    }
}
