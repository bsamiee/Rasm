using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using Rhino;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ScaleMapping {
    public sealed record Linear : ScaleMapping;
    public sealed record Power(double Exponent) : ScaleMapping;
    public sealed record Log(double Base = 10d) : ScaleMapping;
    public sealed record SymmetricLog(double Threshold = 1d) : ScaleMapping;

    internal Fin<Unit> Validate(Interval range)
        => this switch {
            Linear => unit,
            Power { Exponent: var exponent } => Fault.Unless(RhinoMath.IsValidDouble(exponent) && exponent > 0d, RhinoReason.OutOfRange, exponent),
            Log { Base: var radix } => (
                    Fault.Unless(RhinoMath.IsValidDouble(radix) && radix > 1d, RhinoReason.OutOfRange, radix),
                    Fault.Unless(RhinoMath.IsValidDouble(range.Min) && range.Min > 0d, RhinoReason.OutOfRange, range))
                .Apply(static (_, _) => unit).As(),
            SymmetricLog { Threshold: var threshold } => Fault.Unless(RhinoMath.IsValidDouble(threshold) && threshold > 0d, RhinoReason.OutOfRange, threshold),
        };

    public double Project(double value)
        => this switch {
            Linear => value,
            Power { Exponent: var exponent } => double.CopySign(Math.Pow(double.Abs(value), exponent), value),
            Log { Base: var radix } => Math.Log(value, radix),
            SymmetricLog { Threshold: var threshold } => double.CopySign(MathNet.Numerics.SpecialFunctions.Log1p(double.Abs(value) / threshold), value),
        };

    public Fin<Axis> ToAxis(AxisRange domain, Option<Notation> notation)
        => this switch {
            Linear => new Axis.Linear(domain) { Notation = notation },
            Power { Exponent: var exponent } => Factor.Validated((float)exponent).Map(power => (Axis)new Axis.Linear(domain) { Exponent = power, Notation = notation }),
            Log { Base: var radix } => Axis.Log.Validated(domain, (float)radix).Map(log => (Axis)(log with { Notation = notation })),
            SymmetricLog { Threshold: var threshold } => Factor.Validated((float)threshold).Map(constant => (Axis)new Axis.SymLog(domain) { Constant = constant, Notation = notation }),
        };
}

public closed record OutOfRangePolicy {
    public sealed record Clamp : OutOfRangePolicy;
    public sealed record Transparent : OutOfRangePolicy;
    public sealed record Fixed(Color Below, Color Above) : OutOfRangePolicy;
}

public sealed record ColorCategory(int Code, string Label, Color Color);

public sealed record FalseColorScale(Interval Range, ColorRamp Ramp) {
    public int Samples { get; init; } = 256;
    public Option<Notation> Notation { get; init; }
    public ScaleMapping Mapping { get; init; } = new ScaleMapping.Linear();
    public OutOfRangePolicy OutOfRange { get; init; } = new OutOfRangePolicy.Clamp();
    public Color Missing { get; init; } = Color.Transparent;
    public double UnitScale { get; init; } = 1d;
    public Option<LengthUnit> Unit { get; init; }

    public static double UnitFactor(LengthUnit from, LengthUnit to) => LengthUnit.Scale(in from, in to);

    // --- [TABLES]

    public Fin<ColorLookup> Compile()
        => from stops in Fault.Unless(!Ramp.Stops.IsEmpty, RhinoReason.Missing, Ramp)
           from range in Fault.Unless(Range.IsValid && !Range.IsSingleton, RhinoReason.Invalid, Range)
           from scale in Fault.Unless(RhinoMath.IsValidDouble(UnitScale) && UnitScale > 0d, RhinoReason.OutOfRange, UnitScale)
           from mapped in Mapping.Validate(Range)
           from count in Fault.Unless(Samples > 1 && Samples <= System.Array.MaxLength, RhinoReason.OutOfRange, Samples)
           let last = Samples - 1
           from table in toSeq(Enumerable.Range(0, Samples)).TraverseM(sample => Ramp.At(Fraction.Clamped(sample / (float)last))
               .Bind(static color => color.Literal)
               .Map(RhinoTheme.ToColor)
               .ToFin(Fault.Of(RhinoReason.Unsupported, (Ramp, Sample: sample)))).As()
           let start = Mapping.Project(Range.T0)
           let span = Mapping.Project(Range.T1) - start
           from validSpan in Fault.Unless(RhinoMath.IsValidDouble(start) && RhinoMath.IsValidDouble(span) && span is not 0d, RhinoReason.Invalid, (Range, Mapping))
           let colors = table.ToArray()
           let ends = OutOfRange switch {
               OutOfRangePolicy.Clamp => Range.IsIncreasing ? (Below: colors[0], Above: colors[last]) : (Below: colors[last], Above: colors[0]),
               OutOfRangePolicy.Transparent => (Below: Color.Transparent, Above: Color.Transparent),
               OutOfRangePolicy.Fixed { Below: var below, Above: var above } => (Below: below, Above: above),
           }
           select ColorLookup.Continuous(colors, Range.Min, Range.Max, start, span, UnitScale, Mapping, ends.Below, ends.Above, Missing);

    public Fin<Func<double, Color>> Tabulate() => Compile().Map(static lookup => (Func<double, Color>)lookup.Map);

    // --- [LEGEND]

    public Fin<ColorAxis> Axis
        => from range in Fault.Unless(Range.IsValid && !Range.IsSingleton, RhinoReason.Invalid, Range)
           from scale in Fault.Unless(RhinoMath.IsValidDouble(UnitScale) && UnitScale > 0d, RhinoReason.OutOfRange, UnitScale)
           from mapped in Mapping.Validate(Range)
           from domain in AxisRange.Validated((float)Range.T0, (float)Range.T1)
           from axis in Mapping.ToAxis(domain, Notation)
           select new ColorAxis(axis, Ramp);

    public Fin<Legend.Ramp> Legend => Axis.Map(static axis => new Legend.Ramp(axis));
}

public closed record AnalysisPalette {
    public sealed record Continuous(FalseColorScale Scale) : AnalysisPalette;

    public sealed record Categorical(Seq<ColorCategory> Categories) : AnalysisPalette {
        public Color Missing { get; init; } = Color.Transparent;
        public Color Unmatched { get; init; } = Color.Transparent;
    }

    public static implicit operator AnalysisPalette(FalseColorScale scale) => new Continuous(scale);

    public Fin<ColorLookup> Compile()
        => this switch {
            Continuous { Scale: var scale } => scale.Compile(),
            Categorical categorical => Validated(categorical).Map(rows => ColorLookup.Categorical(
                rows.ToFrozenDictionary(static row => row.Code, static row => row.Color),
                categorical.Missing,
                categorical.Unmatched)),
        };

    public Fin<Axis> DomainAxis
        => this switch {
            Continuous { Scale: var scale } => scale.Axis.Map(static axis => axis.Axis),
            Categorical categorical => Validated(categorical)
                .Bind(static rows => Axis.Band.Validated(rows.Map(static row => row.Label), Fraction.MinValue).Map(static band => (Axis)band)),
        };

    public Fin<Legend> Legend
        => this switch {
            Continuous { Scale: var scale } => scale.Legend.Map(static ramp => (Legend)ramp),
            Categorical categorical => Validated(categorical).Map(static rows => (Legend)new Legend.Swatches(rows.Map(static row =>
                new Series(new Key.Ordinal(unchecked((uint)row.Code)), row.Label, new Figure.Region()) {
                    Color = new ColorValue.Fixed(RhinoTheme.ToUnicolour(row.Color)),
                }).Strict())),
        };

    private static Fin<Seq<ColorCategory>> Validated(Categorical categorical)
        => Fault.Unless(!categorical.Categories.IsEmpty, RhinoReason.Missing, categorical)
            .Bind(_ => Conversions.Unique(categorical.Categories, static row => row.Code));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ColorLookup {
    private readonly Color[]? _table;
    private readonly double _min;
    private readonly double _max;
    private readonly double _start;
    private readonly double _span;
    private readonly double _unitScale;
    private readonly ScaleMapping? _mapping;
    private readonly Color _below;
    private readonly Color _above;
    private readonly FrozenDictionary<int, Color>? _categories;
    private readonly Color _unmatched;

    private ColorLookup(
        Color[]? table, double min, double max, double start, double span, double unitScale, ScaleMapping? mapping,
        Color below, Color above, FrozenDictionary<int, Color>? categories, Color missing, Color unmatched) {
        _table = table;
        _min = min;
        _max = max;
        _start = start;
        _span = span;
        _unitScale = unitScale;
        _mapping = mapping;
        _below = below;
        _above = above;
        _categories = categories;
        Missing = missing;
        _unmatched = unmatched;
    }

    public Color Missing { get; }

    internal static ColorLookup Continuous(
        Color[] table, double min, double max, double start, double span, double unitScale, ScaleMapping mapping,
        Color below, Color above, Color missing)
        => new(table, min, max, start, span, unitScale, mapping, below, above, categories: null, missing, unmatched: Color.Transparent);

    internal static ColorLookup Categorical(FrozenDictionary<int, Color> categories, Color missing, Color unmatched)
        => new(table: null, min: 0d, max: 0d, start: 0d, span: 0d, unitScale: 1d, mapping: null,
            below: Color.Transparent, above: Color.Transparent, categories, missing, unmatched);

    public Color Map(double value) {
        if (!RhinoMath.IsValidDouble(value))
            return Missing;
        if (_categories is not null)
            return value is >= int.MinValue and <= int.MaxValue && double.Truncate(value) == value
                ? MapCode((int)value)
                : _unmatched;
        double scaled = value * _unitScale;
        if (!RhinoMath.IsValidDouble(scaled))
            return Missing;
        if (scaled < _min)
            return _below;
        if (scaled > _max)
            return _above;
        double at = (_mapping!.Project(scaled) - _start) / _span;
        return RhinoMath.IsValidDouble(at)
            ? _table![int.Clamp((int)Math.Round(double.Clamp(at, 0d, 1d) * (_table.Length - 1), MidpointRounding.ToEven), 0, _table.Length - 1)]
            : Missing;
    }

    public Color Map(Option<double> value) => value.Match(Some: Map, None: () => Missing);

    public Color MapCode(int code)
        => _categories is not null
            ? (_categories.TryGetValue(code, out Color color) ? color : _unmatched)
            : Map(code);

    public Fin<Unit> Paint(ReadOnlySpan<double> values, Span<Color> destination) {
        if (destination.Length != values.Length)
            return Fault.Of(RhinoReason.Mismatched, (values.Length, destination.Length));
        for (int index = 0; index < values.Length; index++)
            destination[index] = Map(values[index]);
        return unit;
    }

    public Fin<Unit> Paint(ReadOnlySpan<Option<double>> values, Span<Color> destination) {
        if (destination.Length != values.Length)
            return Fault.Of(RhinoReason.Mismatched, (values.Length, destination.Length));
        for (int index = 0; index < values.Length; index++)
            destination[index] = Map(values[index]);
        return unit;
    }

    public Fin<Unit> Paint(ReadOnlySpan<int> codes, Span<Color> destination) {
        if (destination.Length != codes.Length)
            return Fault.Of(RhinoReason.Mismatched, (codes.Length, destination.Length));
        for (int index = 0; index < codes.Length; index++)
            destination[index] = MapCode(codes[index]);
        return unit;
    }
}
