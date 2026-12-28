using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Settings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
    extension(ColorGradient gradient) {
        internal bool Enabled => gradient.GradientType is GradientType.Linear or GradientType.Radial;
    }

    extension(ColorRamp) {
        public static Fin<ColorRamp> Of(ColorGradient gradient)
            => toSeq(gradient.GetColorStops())
                .Traverse(static stop => Fraction.Validated((float)stop.Position)
                    .Map(at => new RampStop(RhinoTheme.ToUnicolour(stop.Color), at)))
                .As()
                .Bind(static stops => Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, nameof(ColorGradient.GetColorStops))
                    .Map(ColorRamp (_) => new ColorRamp.Smooth(stops) { Space = Wacton.Unicolour.ColourSpace.Rgb }));
    }

    extension(ColorRamp ramp) {
        public IO<Unit> Write(ColorGradient gradient)
            => from drawn in IO.lift(() => ramp.Flattened().Filter(static smooth => !smooth.Stops.IsEmpty)
                   .ToFin(Fault.Of(RhinoReason.Missing, nameof(ColorRamp.Stops))))
               from written in IO.lift(() => gradient.SetColorStops(drawn.Stops.Map(static stop => new ColorStop(RhinoTheme.ToColor(stop.Color), (float)stop.At)).Strict()))
               select written;
    }
}
