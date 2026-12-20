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

// --- [MODELS] --------------------------------------------------------------------------

public closed record OutOfRangePolicy {
    public sealed record Clamp : OutOfRangePolicy;
    public sealed record Transparent : OutOfRangePolicy;
    public sealed record Fixed(Color Below, Color Above) : OutOfRangePolicy;
}

public sealed record ColorCategory(int Code, string Label, Color Color);

public sealed record FalseColorScale(Interval Range, ColorRamp Ramp) {
    public int Samples { get; init; } = 256;
    public Option<Notation> Notation { get; init; }
    public ScaleCurve Mapping { get; init; } = new ScaleCurve.Linear();
    public OutOfRangePolicy OutOfRange { get; init; } = new OutOfRangePolicy.Clamp();
    public Color Missing { get; init; } = Color.Transparent;
    public double UnitScale { get; init; } = 1d;
    public Option<LengthUnit> Unit { get; init; }

    public static double UnitFactor(LengthUnit from, LengthUnit to) => LengthUnit.Scale(in from, in to);

    private Fin<(double Start, double Span)> Domain
        => from stops in Fault.Unless(!Ramp.Stops.IsEmpty, RhinoReason.Missing, Ramp)
           from range in Fault.Unless(Range.IsValid && !Range.IsSingleton, RhinoReason.Invalid, Range)
           from scale in Fault.Unless(RhinoMath.IsValidDouble(UnitScale) && UnitScale > 0d, RhinoReason.OutOfRange, UnitScale)
           from curve in Fault.Unless(Mapping switch {
               ScaleCurve.Linear => true,
               ScaleCurve.Power power => power.Exponent is > 0d and < double.PositiveInfinity,
               ScaleCurve.Log log => log.Base is > 1d and < double.PositiveInfinity && Range.Min > 0d,
               ScaleCurve.SymmetricLog log => log.Threshold is > 0d and < double.PositiveInfinity,
               ScaleCurve.Periodic periodic => periodic.Period == double.Abs(Range.Length),
           }, RhinoReason.OutOfRange, Mapping)
           let start = Mapping.Warped(Range.T0)
           let span = Mapping.Warped(Range.T1) - start
           from valid in Fault.Unless(RhinoMath.IsValidDouble(start) && RhinoMath.IsValidDouble(span) && span is not 0d, RhinoReason.Invalid, (Range, Mapping))
           select (start, span);

    // --- [TABLES]

    public Fin<ColorLookup> Compile(LengthUnit units = default)
        => from domain in Domain
           let factor = UnitScale * Unit.Filter(target => !LengthUnit.IsNone(in target) && !LengthUnit.IsNone(in units)).Map(target => UnitFactor(units, target)).IfNone(1d)
           from scaled in Fault.Unless(RhinoMath.IsValidDouble(factor) && factor > 0d, RhinoReason.OutOfRange, factor)
           from count in Fault.Unless(Samples > 1 && Samples <= System.Array.MaxLength, RhinoReason.OutOfRange, Samples)
           from table in toSeq(Enumerable.Range(0, Samples)).TraverseM(sample => Ramp.At(Fraction.Clamped(sample / (float)(Samples - 1)))
               .Bind(static color => color.Literal).Map(RhinoTheme.ToColor)
               .ToFin(Fault.Of(RhinoReason.Unsupported, (Ramp, Sample: sample)))).As()
           select Lookup(table.ToArray(), domain, factor);

    private ColorLookup Lookup(Color[] colors, (double Start, double Span) domain, double factor) {
        (Color below, Color above) = OutOfRange switch {
            OutOfRangePolicy.Clamp => Range.IsIncreasing ? (colors[0], colors[^1]) : (colors[^1], colors[0]),
            OutOfRangePolicy.Transparent => (Color.Transparent, Color.Transparent),
            OutOfRangePolicy.Fixed fixedColors => (fixedColors.Below, fixedColors.Above),
        };
        Scale scale = Scale.Free with { Curve = Mapping, Low = Range.Min, High = Range.Max };
        return new ColorLookup(Missing, raw => (raw * factor) switch {
            var value when !RhinoMath.IsValidDouble(value) => Missing,
            var value when Mapping is ScaleCurve.Periodic => At(scale.Nearest(value)),
            var value when value < Range.Min => below,
            var value when value > Range.Max => above,
            var value => At(value),
        });

        Color At(double value) {
            double position = (Mapping.Warped(value) - domain.Start) / domain.Span;
            return RhinoMath.IsValidDouble(position)
                ? colors[(int)double.Round(double.Clamp(position, 0d, 1d) * (colors.Length - 1), MidpointRounding.ToEven)]
                : Missing;
        }
    }

    public Fin<Func<double, Color>> Tabulate(LengthUnit units = default) => Compile(units).Map(static lookup => (Func<double, Color>)lookup.Map);

    // --- [LEGEND]

    public Fin<ColorAxis> Axis
        => from domain in Domain
           from range in AxisRange.Validated((float)Range.T0, (float)Range.T1)
           from axis in Mapping.ToAxis(range, Notation)
           select new ColorAxis(axis, Ramp);

    public Fin<Legend.Ramp> Legend => Axis.Map(static axis => new Legend.Ramp(axis));
}

public closed record AnalysisPalette {
    public sealed record Continuous(FalseColorScale Scale) : AnalysisPalette;

    public sealed record Categorical(Seq<ColorCategory> Categories) : AnalysisPalette {
        public Color Missing { get; init; } = Color.Transparent;
        public Color Unmatched { get; init; } = Color.Transparent;

        internal Fin<Seq<ColorCategory>> Rows => Fault.Unless(!Categories.IsEmpty, RhinoReason.Missing, this)
            .Bind(_ => Conversions.Unique(Categories, static row => row.Code));
    }

    public static implicit operator AnalysisPalette(FalseColorScale scale) => new Continuous(scale);

    public Fin<ColorLookup> Compile(LengthUnit units = default)
        => this switch {
            Continuous continuous => continuous.Scale.Compile(units),
            Categorical categorical => categorical.Rows.Map(rows => {
                FrozenDictionary<int, Color> colors = rows.ToFrozenDictionary(static row => row.Code, static row => row.Color);
                return new ColorLookup(categorical.Missing, value => value is >= int.MinValue and <= int.MaxValue && double.IsInteger(value)
                    && colors.TryGetValue((int)value, out Color color) ? color : categorical.Unmatched);
            }),
        };

    public Fin<Axis> DomainAxis
        => this switch {
            Continuous continuous => continuous.Scale.Axis.Map(static axis => axis.Axis),
            Categorical categorical => categorical.Rows.Bind(static rows =>
                Axis.Band.Validated(rows.Map(static row => row.Label), Fraction.MinValue).Map(static band => (Axis)band)),
        };

    public Fin<Legend> Legend
        => this switch {
            Continuous continuous => continuous.Scale.Legend.Map(static ramp => (Legend)ramp),
            Categorical categorical => categorical.Rows.Map(static rows => (Legend)new Legend.Swatches(rows.Map(static row =>
                new Series(new Key.Ordinal(unchecked((uint)row.Code)), row.Label, new Figure.Region()) {
                    Color = new ColorValue.Fixed(RhinoTheme.ToUnicolour(row.Color)),
                }).Strict())),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ColorLookup {
    private readonly Func<double, Color> _lookup;

    internal ColorLookup(Color missing, Func<double, Color> lookup) => (Missing, _lookup) = (missing, lookup);

    public Color Missing { get; }
    public Color Map(double value) => RhinoMath.IsValidDouble(value) ? _lookup(value) : Missing;
    public Color Map(Option<double> value) => Map(value.IfNone(double.NaN));
    public Color MapCode(int code) => Map((double)code);

    public Fin<Unit> Paint(ReadOnlySpan<double> values, Span<Color> destination) => Paint(values, destination, Map);
    public Fin<Unit> Paint(ReadOnlySpan<Option<double>> values, Span<Color> destination) => Paint(values, destination, Map);
    public Fin<Unit> Paint(ReadOnlySpan<int> codes, Span<Color> destination) => Paint(codes, destination, MapCode);

    private static Fin<Unit> Paint<T>(ReadOnlySpan<T> values, Span<Color> destination, Func<T, Color> map) {
        if (destination.Length != values.Length)
            return Fault.Of(RhinoReason.Mismatched, (values.Length, destination.Length));
        for (int index = 0; index < values.Length; index++)
            destination[index] = map(values[index]);
        return unit;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnalysisAxes {
    extension(ScaleCurve curve) {
        public Fin<Axis> ToAxis(AxisRange domain, Option<Notation> notation = default)
            => Axis.Over(Scale.Free with { Curve = curve, Low = domain.From, High = domain.To, Origin = domain.Low })(Reach.Empty)
                .Bind(axis => axis.WithDomain(domain).ToFin(Fault.Of(RhinoReason.Invalid, domain)))
                .Map(axis => axis with { Notation = notation });
    }
}
