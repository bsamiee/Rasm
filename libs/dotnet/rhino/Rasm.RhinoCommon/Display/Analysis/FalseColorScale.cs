using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Rhino;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FalseColorScale(Interval Range, ColorRamp Ramp) {
    public int Samples { get; init; } = 256;
    public Option<Quantity> Quantity { get; init; }

    // --- [TABLES]

    public Fin<Func<double, Color>> Tabulate()
        => from stops in Fault.Unless(!Ramp.Stops.IsEmpty, RhinoReason.Missing, Ramp)
           from range in Fault.Unless(Range.IsValid, RhinoReason.Invalid, Range)
           from count in Fault.Unless(Samples > 1, RhinoReason.OutOfRange, Samples)
           from table in toSeq(Enumerable.Sequence(0, Samples - 1, 1))
               .Traverse(sample => Ramp.At(Fraction.Clamped(sample / (float)(Samples - 1))).Bind(static color => color.Literal).ToFin(Fault.Of(RhinoReason.Unsupported, (Ramp, Sample: sample))))
               .As()
           let colors = table.Map(static color => (Rgb: color.MapToRgbGamut().Rgb.Byte255, Alpha: color.Alpha.A255)).Map(static held => Color.FromArgb(held.Alpha, held.Rgb.R, held.Rgb.G, held.Rgb.B)).ToArray()
           select fun((double value) => Range.NormalizedParameterAt(value) switch {
               var fraction when RhinoMath.IsValidDouble(fraction) => colors[(int)Math.Round(double.Clamp(fraction, 0d, 1d) * (colors.Length - 1), MidpointRounding.ToEven)],
               _ => Color.Transparent,
           });

    // --- [LEGEND]

    public Fin<ColorAxis> Axis
        => AxisRange.Validated((float)Range.T0, (float)Range.T1).Map(range => new ColorAxis(new Axis.Linear(range) { Quantity = Quantity }, Ramp));

    public Fin<Legend.Ramp> Legend => Axis.Map(static axis => new Legend.Ramp(axis));
}
