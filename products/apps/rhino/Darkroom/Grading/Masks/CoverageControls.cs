using System.Globalization;
using Darkroom.Pictures;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Masks;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Imaging;
using Wacton.Unicolour;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CoverageControls {
    internal static Unicolour Outline { get; } = new(ColourSpace.Rgb, 1d);

    internal static CoverageSource.Ramp DefaultRamp { get; } = new(new UnitLine(
        UnitPoint.Center with { Y = Fraction.Clamped(0.25f) }, UnitPoint.Center with { Y = Fraction.Clamped(0.75f) }));

    internal static Notation.Number Stops => new(1) { Signed = true, Suffix = Wording.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops => new Scale(Stops).Within(ScopeKind.Stops.Low, ScopeKind.Stops.High) with { Step = 0.1d };

    internal static CoverageHandles In(CultureInfo culture) {
        string Word(string key) => Wording.Write(culture, key);
        return new(LightStops, Outline, (Word("Part.Gradient"), Word("Vary.Place"), Word("Pill.Light"), Word("Pill.Distance"),
            (Word("Part.Near"), Word("Part.Far")), Word("Vary.PatchSize"), Word("Vary.Softness")));
    }
}
