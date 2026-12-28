using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Settings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Drawing;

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
            => from drawn in IO.lift(() => ramp.Opacity.IsSome
                   ? ramp.Flattened().Map<ColorRamp>(static smooth => smooth).ToFin(Fault.Of(RhinoReason.Missing, nameof(ColorRamp.Stops)))
                   : Fin.Succ(ramp))
               from written in IO.lift(() => {
                   Seq<ColorStop> stops = drawn.Stops.Map(static stop => new ColorStop(RhinoTheme.ToColor(stop.Color), (float)stop.At)).Strict();
                   gradient.SetColorStops(drawn switch {
                       ColorRamp.Stepped => stops
                           .Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until)))
                           .Flatten(),
                       ColorRamp.Smooth or ColorRamp.Mapped => stops,
                   });
               })
               select written;
    }
}
