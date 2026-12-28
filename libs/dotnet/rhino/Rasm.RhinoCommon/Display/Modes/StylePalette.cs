using System.Drawing;
using Rasm.RhinoCommon.Settings;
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

        internal Color Shifted(Unicolour from, Unicolour to) {
            (double light, double a, double b) = RhinoTheme.ToUnicolour(color).GetRepresentation(ColourSpace.Oklab);
            (double oldLight, double oldA, double oldB) = from.GetRepresentation(ColourSpace.Oklab);
            (double newLight, double newA, double newB) = to.GetRepresentation(ColourSpace.Oklab);
            return from.Equals(to) ? color : RhinoTheme.ToColor(new Unicolour(ColourSpace.Oklab, light + newLight - oldLight, a + newA - oldA, b + newB - oldB));
        }
    }
}
