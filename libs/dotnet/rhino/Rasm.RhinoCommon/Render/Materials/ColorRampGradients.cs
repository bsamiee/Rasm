using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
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
            => IO.lift(() => {
                Seq<ColorStop> stops = ramp.Stops.Map(static stop => new ColorStop(RhinoTheme.ToColor(stop.Color), (float)stop.At)).Strict();
                gradient.SetColorStops(ramp switch {
                    ColorRamp.Stepped => stops
                        .Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until)))
                        .Flatten(),
                    ColorRamp.Smooth or ColorRamp.Mapped => stops,
                });
            });
    }
}
