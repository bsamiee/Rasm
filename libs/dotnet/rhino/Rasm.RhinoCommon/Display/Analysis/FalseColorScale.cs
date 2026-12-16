using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Rhino;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FalseColorScale(Interval Range, ColorRamp Ramp) {
    public int Samples { get; init; } = 256;
    public Option<Notation> Notation { get; init; }

    // --- [TABLES]

    public Fin<Func<double, Color>> Tabulate()
        => from stops in Fault.Unless(!Ramp.Stops.IsEmpty, RhinoReason.Missing, Ramp)
           from range in Fault.Unless(Range.IsValid && !Range.IsSingleton, RhinoReason.Invalid, Range)
           from count in Fault.Unless(Samples > 1 && Samples <= System.Array.MaxLength, RhinoReason.OutOfRange, Samples)
           let last = Samples - 1
           from table in toSeq(Enumerable.Range(0, Samples)).FoldM(Seq<Color>(), (colors, sample) => Ramp.At(Fraction.Clamped(sample / (float)last))
               .Bind(static color => color.Literal)
               .Map(RhinoTheme.ToColor)
               .ToFin(Fault.Of(RhinoReason.Unsupported, (Ramp, Sample: sample))).Map(colors.Add)).As()
           let colors = table.ToArray()
           select fun((double value) => RhinoMath.IsValidDouble(value) ? Range.NormalizedParameterAt(double.Clamp(value, Range.Min, Range.Max)) switch {
               var fraction when RhinoMath.IsValidDouble(fraction) => colors[(int)Math.Round(double.Clamp(fraction, 0d, 1d) * last, MidpointRounding.ToEven)],
               _ => Color.Transparent,
           } : Color.Transparent);

    // --- [LEGEND]

    public Fin<ColorAxis> Axis => AxisRange.Validated((float)Range.T0, (float)Range.T1).Map(range => new ColorAxis(new Axis.Linear(range) { Notation = Notation }, Ramp));

    public Fin<Legend.Ramp> Legend => Axis.Map(static axis => new Legend.Ramp(axis));
}
