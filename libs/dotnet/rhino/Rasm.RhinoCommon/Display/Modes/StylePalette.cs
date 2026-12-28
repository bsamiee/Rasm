using System.Drawing;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StylePalette(Unicolour Paper, Unicolour Ink) {
    public Option<Unicolour> Horizon { get; init; }
    public Option<Unicolour> Surface { get; init; }
    public Option<Unicolour> Accent { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StyleColors {
    extension(Option<Color> color) {
        internal Option<Color> Unnamed() => color.Map(static held => held.Unnamed());
    }

    extension(Color color) {
        internal Color Unnamed() => color.IsEmpty ? color : Color.FromArgb(color.ToArgb());

        internal Unicolour ToUnicolour() => new(ColourSpace.Rgb255, color.R, color.G, color.B);

        internal Color Shifted(Unicolour from, Unicolour to) {
            (double light, double a, double b) = color.ToUnicolour().GetRepresentation(ColourSpace.Oklab);
            (double oldLight, double oldA, double oldB) = from.GetRepresentation(ColourSpace.Oklab);
            (double newLight, double newA, double newB) = to.GetRepresentation(ColourSpace.Oklab);
            return from.Equals(to) ? color : new Unicolour(ColourSpace.Oklab, light + newLight - oldLight, a + newA - oldA, b + newB - oldB).ToColor();
        }
    }

    extension(Unicolour color) {
        internal Color ToColor() {
            Rgb255 rgb = color.Rgb.Byte255.Clipped;
            return Color.FromArgb(rgb.R, rgb.G, rgb.B);
        }
    }
}
