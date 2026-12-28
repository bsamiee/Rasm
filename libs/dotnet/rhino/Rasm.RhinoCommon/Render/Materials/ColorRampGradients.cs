using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing.Values;
using Rhino.Display;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
    extension(ColorRamp) {
        public static Fin<ColorRamp> Of(ColorGradient gradient)
            => toSeq(gradient.GetColorStops())
                .Traverse(static stop => Fraction.Validated((float)stop.Position)
                    .Map(at => new Skia.Media.Stop(new Skia.Media.ColorValue.Fixed(RhinoTheme.ToUnicolour(stop.Color)), at)))
                .As()
                .Bind(static stops => Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, nameof(ColorGradient.GetColorStops))
                    .Map(ColorRamp (_) => new ColorRamp.Smooth(stops) { Space = Wacton.Unicolour.ColourSpace.Rgb }));
    }

    extension(ColorRamp ramp) {
        public IO<Unit> Write(ColorGradient gradient)
            => IO.lift(() => ramp.Stops
                    .Traverse(static stop => stop.Color.Literal.Map(color => new ColorStop(RhinoTheme.ToColor(color), (float)stop.At)))
                    .As()
                    .ToFin(Fault.Of(RhinoReason.Unsupported, ramp)))
                .Map(stops => ramp switch {
                    ColorRamp.Stepped => stops
                        .Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until)))
                        .Flatten(),
                    ColorRamp.Smooth or ColorRamp.Mapped => stops,
                })
                .Bind(stops => IO.lift(() => gradient.SetColorStops(stops)));
    }
}
