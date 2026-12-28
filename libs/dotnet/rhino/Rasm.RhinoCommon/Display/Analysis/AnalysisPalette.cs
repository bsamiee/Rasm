using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rhino;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record AnalysisPalette {
    public Color Missing { get; init; } = Color.Transparent;

    public abstract Fin<Axis> DomainAxis { get; }

    public abstract Fin<Legend> Legend { get; }

    public abstract Fin<Func<double, Color>> Tabulate(LengthUnit units = default);
}

public sealed record FalseColorScale(Interval Range, ColorRamp Ramp) : AnalysisPalette {
    public int Samples { get; init; } = 256;
    public Option<Notation> Notation { get; init; }
    public ScaleCurve Mapping { get; init; } = new ScaleCurve.Linear();
    public Option<(Color Below, Color Above)> OutOfRange { get; init; }
    public double UnitScale { get; init; } = 1d;
    public Option<LengthUnit> Unit { get; init; }

    private Fin<(double Start, double Span)> Domain
        => from stops in Fault.Unless(!Ramp.Stops.IsEmpty, RhinoReason.Missing, Ramp)
           from range in Fault.Unless(Range.IsValid && !Range.IsSingleton, RhinoReason.Invalid, Range)
           from scale in Fault.Unless(RhinoMath.IsValidDouble(UnitScale) && UnitScale > 0d, RhinoReason.OutOfRange, UnitScale)
           from curve in Fault.Unless(Mapping switch {
               ScaleCurve.Linear => true,
               ScaleCurve.Power power => power.Exponent is > 0d and < double.PositiveInfinity,
               ScaleCurve.Log log => log.Base is > 1d and < double.PositiveInfinity && Range.Min is > 0d,
               ScaleCurve.SymmetricLog log => log.Threshold is > 0d and < double.PositiveInfinity,
               ScaleCurve.Periodic periodic => periodic.Period == double.Abs(Range.Length),
           }, RhinoReason.OutOfRange, Mapping)
           let start = Mapping.Warped(Range.T0)
           let span = Mapping.Warped(Range.T1) - start
           from valid in Fault.Unless(RhinoMath.IsValidDouble(start) && RhinoMath.IsValidDouble(span) && span is not 0d, RhinoReason.Invalid, (Range, Mapping))
           select (start, span);

    // --- [COLORS]

    public override Fin<Func<double, Color>> Tabulate(LengthUnit units = default)
        => from domain in Domain
           let factor = UnitScale * Unit.Filter(target => !LengthUnit.IsNone(in target) && !LengthUnit.IsNone(in units))
               .Map(target => LengthUnit.Scale(in units, in target)).IfNone(1d)
           from scaled in Fault.Unless(RhinoMath.IsValidDouble(factor) && factor > 0d, RhinoReason.OutOfRange, factor)
           from count in Fault.Unless(Samples > 1 && Samples <= System.Array.MaxLength, RhinoReason.OutOfRange, Samples)
           from table in toSeq(Enumerable.Range(0, Samples)).TraverseM(sample => Ramp.At(Fraction.Clamped(sample / (float)(Samples - 1)))
               .Bind(static color => color.Literal).Map(RhinoTheme.ToColor)
               .ToFin(Fault.Of(RhinoReason.Unsupported, (Ramp, Sample: sample)))).As()
           select Lookup([.. table], domain, factor);

    private Func<double, Color> Lookup(Color[] colors, (double Start, double Span) domain, double factor) {
        (Color below, Color above) = OutOfRange.IfNone(Range.IsIncreasing ? (colors[0], colors[^1]) : (colors[^1], colors[0]));
        Scale scale = Scale.Free with { Curve = Mapping, Low = Range.Min, High = Range.Max };
        return raw => (RhinoMath.IsValidDouble(raw) ? raw * factor : double.NaN) switch {
            var value when !RhinoMath.IsValidDouble(value) => Missing,
            var value when Mapping is ScaleCurve.Periodic => At(scale.Nearest(value)),
            var value when value < scale.Low.At => below,
            var value when value > scale.High.At => above,
            var value => At(value),
        };

        Color At(double value) {
            double position = (Mapping.Warped(value) - domain.Start) / domain.Span;
            return RhinoMath.IsValidDouble(position)
                ? colors[(int)double.Round(double.Clamp(position, 0d, 1d) * (colors.Length - 1), MidpointRounding.ToEven)]
                : Missing;
        }
    }

    // --- [LEGEND]

    public override Fin<Axis> DomainAxis
        => from domain in Domain
           from range in AxisRange.Validated((float)Range.T0, (float)Range.T1)
           from axis in Axis.Over(Scale.Free with { Curve = Mapping, Low = range.From, High = range.To, Origin = range.Low })(Reach.Empty)
           from spanned in axis.WithDomain(range).ToFin(Fault.Of(RhinoReason.Invalid, range))
           select spanned with { Notation = Notation };

    public override Fin<Legend> Legend => DomainAxis.Map<Legend>(axis => new Legend.Ramp(new ColorAxis(axis, Ramp)));
}

public sealed record CategoryColors(params Seq<(int Code, string Label, Color Color)> Rows) : AnalysisPalette {
    public Color Unmatched { get; init; } = Color.Transparent;

    private Fin<Seq<(int Code, string Label, Color Color)>> Distinct
        => Fault.Unless(!Rows.IsEmpty, RhinoReason.Missing, this).Bind(_ => Conversions.Unique(Rows, static row => row.Code));

    public override Fin<Func<double, Color>> Tabulate(LengthUnit units = default)
        => Distinct.Map(Func<double, Color> (rows) => {
            FrozenDictionary<int, Color> colors = rows.ToFrozenDictionary(static row => row.Code, static row => row.Color);
            return value => !RhinoMath.IsValidDouble(value) ? Missing
                : value is >= int.MinValue and <= int.MaxValue && double.IsInteger(value) && colors.TryGetValue((int)value, out Color color) ? color : Unmatched;
        });

    public override Fin<Axis> DomainAxis
        => Distinct.Bind(static rows => Axis.Band.Validated(rows.Map(static row => row.Label), Fraction.MinValue).Map(static band => (Axis)band));

    public override Fin<Legend> Legend
        => Distinct.Map(static rows => (Legend)new Legend.Swatches(rows.Map(static row =>
            new Series(new Key.Ordinal(unchecked((uint)row.Code)), row.Label, new Figure.Region()) {
                Color = new ColorValue.Fixed(RhinoTheme.ToUnicolour(row.Color)),
            }).Strict()));
}
