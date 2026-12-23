using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Mounting;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class AxisRange : IInterpolated<AxisRange> {
    public static AxisRange Unit { get; } = new(0f, 1f);

    public float From { get; }
    public float To { get; }

    internal static Seq<Lens<AxisRange, float>> Ends { get; } = [
        Lens<AxisRange, float>.New(static range => range.From, static from => range => Validated(from, range.To).IfFail(range)),
        Lens<AxisRange, float>.New(static range => range.To, static to => range => Validated(range.From, to).IfFail(range)),
    ];

    public static Option<AxisRange> Around(float low, float high)
        => (low.CompareTo(high), low, MathF.Max(MathF.Abs(low) / 2f, float.Epsilon)) switch {
            (not 0, _, _) => Validated(low, high).ToOption(),
            (_, 0f, _) => Validated(-0.5f, 0.5f).ToOption(),
            (_, _, var half) => Validated(MathF.Max(-float.MaxValue, low - half), MathF.Min(float.MaxValue, low + half)).ToOption(),
        };

    [MethodShape]
    public static Fin<AxisRange> Validated(float from, float to) => TryCreate(from, to, out AxisRange? made, out Fault<SkiaReason>? fault) ? made : fault;

    public float Span => To - From;
    public float Mid => (float)(((double)From + To) / 2d);
    public float Low => float.Min(From, To);
    public float High => float.Max(From, To);

    public bool Contains(float value) => value >= Low && value <= High;

    public Option<AxisRange> Scaled(float from, float to, float factor)
        => Factor.Validated(factor).ToOption()
            .Bind(scale => Validated((float)(to + ((double)From - from) * (float)scale), (float)(to + ((double)To - from) * (float)scale)).ToOption());

    public Option<AxisRange> Shifted(float delta) => Validated(From + delta, To + delta).ToOption();

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float from, ref float to) {
        (from, to) = (Samples.Canonical(from), Samples.Canonical(to));
        validationError = float.IsFinite(from) && float.IsFinite(to) && float.IsFinite(to - from)
            && from.CompareTo(to) is not 0
            ? null : Fault.Of(SkiaReason.Range, (from, to));
    }

    public Option<AxisRange> Toward(AxisRange to, float progress) => Validated(float.Lerp(From, to.From, progress), float.Lerp(To, to.To, progress)).ToOption();

    public float Distance(AxisRange to) => float.Hypot(to.From - From, to.To - To);
}

public closed partial record Axis : IInterpolated<Axis> {
    public sealed record Linear(AxisRange Domain) : Axis(Domain) {
        public Factor Exponent { get; init; } = Factor.Unit;

        public override Seq<(float Value, bool Major)> Ticks(float least) => Exponent == Factor.Unit ? RegularTicks(least) : Separated(RegularTicks(least), least);

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Interval(least).Map(static held => held.Step));

        private protected override void Transformed(Span<double> values, Span<double> room) => Raised(values, room, reversed: false);

        private protected override void Restored(Span<double> values, Span<double> room) => Raised(values, room, reversed: true);

        private void Raised(Span<double> values, Span<double> room, bool reversed) {
            if (Exponent == Factor.Unit) return;
            Span<double> magnitudes = room[..values.Length];
            TensorPrimitives.Abs(values, magnitudes);
            double scale = Math.Abs(float.MaxMagnitude(Domain.From, Domain.To));
            if (!reversed) TensorPrimitives.Divide(magnitudes, scale, magnitudes);
            TensorPrimitives.Pow(magnitudes, reversed ? 1d / (float)Exponent : (float)Exponent, magnitudes);
            if (reversed) TensorPrimitives.Multiply(magnitudes, scale, magnitudes);
            TensorPrimitives.CopySign(magnitudes, values, values);
        }
    }

    public sealed record SymLog(AxisRange Domain) : Axis(Domain) {
        public Factor Constant { get; init; } = Factor.Unit;

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            double constant = (float)Constant;
            double apart = MinimumShare(least) * Depth;
            double decades = Math.Max(1d, Math.Ceiling(apart / Constants.Ln10));
            int powers = int.CreateSaturating(Math.Max(0d, Math.Floor(Math.Log10(Math.Abs(float.MaxMagnitude(Domain.From, Domain.To)) / constant) / decades) + 2d));
            int multiples = decades is 1d && Math.Log(11d / 10d) >= apart ? 9 : 1;
            Seq<(float Value, bool Major)> ticks = toSeq((
                from rank in Enumerable.Range(-powers, 2 * powers + 1)
                from multiple in Enumerable.Range(1, rank is 0 ? 1 : multiples)
                let at = rank is 0 ? 0f : Samples.Canonical((float)Math.CopySign(multiple * constant * Math.Pow(10d, decades * (int.Abs(rank) - 1)), rank))
                where Domain.Contains(at)
                select (Value: at, Major: multiple is 1)).DistinctBy(static tick => tick.Value).OrderBy(static tick => tick.Value).ToArray());
            return Separated(ticks.Filter(static tick => tick.Major).Skip(2).Any() ? ticks : RegularTicks(least), least);
        }

        private protected override void Transformed(Span<double> values, Span<double> room)
            => values.Projected((double)(float)Constant, static (scale, value) => double.CopySign(SpecialFunctions.Log1p(Math.Abs(value) / scale), value));

        private protected override void Restored(Span<double> values, Span<double> room)
            => values.Projected((double)(float)Constant, static (scale, value) => double.CopySign(scale * SpecialFunctions.Expm1(Math.Abs(value)), value));
    }

    public sealed record Log : Axis {
        public float Base { get; }
        public float Reference { get; }

        private Log(AxisRange domain, float @base, float reference) : base(domain) => (Base, Reference) = (@base, reference);

        [MethodShape]
        public static Fin<Log> Validated(AxisRange domain, float @base, float reference = 1f)
            => Fault.Unless(domain.Low > 0f && @base > 1f && float.IsFinite(@base) && reference > 0f && float.IsFinite(reference),
                SkiaReason.Range, (domain, @base, reference)).Map(_ => new Log(domain, @base, reference));

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Base, Reference).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            (double radix, double apart) = (Math.Log(Base), MinimumShare(least) * Depth);
            double stride = double.Max(1d, Math.Ceiling(apart / radix));
            double first = Math.Floor(Power(Domain.Low, Base, Reference) / stride);
            double last = Math.Floor(Power(Domain.High, Base, Reference) / stride);
            double multiples = stride is 1d && SpecialFunctions.Log1p(1d / (Base - 1d)) >= apart
                ? double.Min(Math.Ceiling(Base) - 1d, Densest / double.Max(1d, last - first + 1d)) : 1d;
            Seq<(float Value, bool Major)> ticks = toSeq((from rank in Lattice(first, last)
                                                          let decade = Reference * Math.Pow(Base, rank * stride)
                                                          from multiple in Lattice(1d, multiples)
                                                          let at = (float)(multiple * decade)
                                                          where Domain.Contains(at)
                                                          select (Value: at, Major: multiple is 1d)).DistinctBy(static tick => tick.Value)).Strict();
            int majors = ticks.Count(static tick => tick.Major);
            return majors >= 2 || (majors is 1 && Depth >= radix) ? ticks : Separated(RegularTicks(least), least);
        }

        internal override Func<float, string> Formatter(QuantityFormat format, float least = Resolution) {
            Func<float, string> plain = base.Formatter(format, least);
            string radix = Base.ToString(format.Culture);
            return Notation.IsSome ? plain : value => value is > 0f and < float.PositiveInfinity ? FormatPositive(value) : plain(value);

            string FormatPositive(float value) {
                double power = Power(value, Base, Reference);
                return (double.IsInteger(power), Reference) switch {
                    (true, 1f) => radix + string.Concat(int.CreateSaturating(power).ToString(CultureInfo.InvariantCulture).Select(static digit => digit is '-' ? '⁻' : "⁰¹²³⁴⁵⁶⁷⁸⁹"[digit - '0'])),
                    (true, _) => int.CreateSaturating(power).ToString("+0;-0;0", format.Culture),
                    _ => plain(value),
                };
            }
        }

        private protected override void Transformed(Span<double> values, Span<double> room) {
            TensorPrimitives.Max(values, 0d, values);
            TensorPrimitives.Log(values, values);
        }

        private protected override void Restored(Span<double> values, Span<double> room) => TensorPrimitives.Exp(values, values);
    }

    public sealed record Band : Axis {
        public Seq<string> Labels { get; }
        public Fraction Padding { get; }

        private Band(AxisRange domain, Seq<string> labels, Fraction padding) : base(domain) => (Labels, Padding) = (labels, padding);

        [MethodShape]
        public static Fin<Band> Validated(Seq<string> labels, Fraction padding) => AxisRange.Validated(-0.5f, labels.Count - 0.5f).Map(domain => new Band(domain, labels, padding));

        public static Func<Reach, Fin<Axis>> Over(Seq<string> labels, Fraction padding) => _ => Validated(labels, padding).Map(static band => (Axis)band);

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            double stride = double.Max(1d, Math.Ceiling(MinimumShare(least) * MathF.Abs(Domain.Span)));
            return toSeq(Lattice(Math.Ceiling(double.Max(0d, Domain.Low) / stride), Math.Floor(double.Min(Labels.Count - 1, Domain.High) / stride))
                .Select(index => (Value: (float)(index * stride), Major: true)));
        }

        public float Edge(float value, int steps) => float.Clamp(MathF.Round(value + 0.5f, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span), 0f, Labels.Count) - 0.5f;

        internal Option<AxisRange> BandAt(float value) {
            int index = Indexed(float.Round(value, MidpointRounding.ToEven));
            float half = float.CopySign(0.5f, Domain.Span);
            return AxisRange.Validated(index - half, index + half).ToOption();
        }

        internal override float Snapped(float value, int steps, float least) => Constrained(Indexed(MathF.Round(value, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span)));

        internal override Func<float, string> Formatter(QuantityFormat format, float least = Resolution) => value => Labels[Indexed(MathF.Round(value, MidpointRounding.ToEven))];

        private int Indexed(float value) => int.Clamp(int.CreateSaturating(value), 0, Labels.Count - 1);
    }

    public sealed record Aligned : Axis {
        private readonly LinearSpline _forward;
        private readonly LinearSpline _inverse;

        public Axis Basis { get; }
        public Seq<(float Value, float Share)> Stops { get; }

        private Aligned(Axis basis, Seq<(float Value, float Share)> stops, LinearSpline forward, LinearSpline inverse) : base(basis.Domain, basis.Notation)
            => (Basis, Stops, _forward, _inverse, Unit, Name) = (basis, stops, forward, inverse, basis.Unit, basis.Name);

        [MethodShape]
        public static Fin<Aligned> Validated(Axis basis, Seq<(float Value, float Share)> stops) {
            Seq<(float Value, float Share)> knots = toSeq(stops.OrderBy(static stop => stop.Share)).Strict();
            float[] positions = [.. knots.Map(static stop => stop.Value)];
            basis.Fractions(positions);
            return from valid in Fault.Unless(knots.Count >= 2 && knots.ForAll(static stop => stop.Share is >= 0f and <= 1f)
                && TensorPrimitives.IsFiniteAll(positions), SkiaReason.Range, stops)
                   from ordered in Fault.Unless(Enumerable.Range(1, knots.Count - 1).All(index =>
                       knots[index - 1].Share < knots[index].Share && positions[index - 1] < positions[index]), SkiaReason.Order, stops)
                   let inputs = System.Array.ConvertAll(positions, static value => (double)value)
                   let outputs = (double[])[.. knots.Map(static stop => (double)stop.Share)]
                   select new Aligned(basis, knots, LinearSpline.InterpolateSorted(inputs, outputs), LinearSpline.InterpolateSorted(outputs, inputs));
        }

        public bool Equals([NotNullWhen(true)] Aligned? other) => other is not null && base.Equals(other) && Basis == other.Basis && Stops == other.Stops;

        public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Basis, Stops);

        public override Option<Axis> Toward(Axis to, float progress)
            => to is Aligned other && Stops.Count == other.Stops.Count && Notation == other.Notation
                ? Basis.Toward(other.Basis, progress).Bind(axis => Validated(axis, Stops.Zip(other.Stops, (from, end) =>
                    (float.Lerp(from.Value, end.Value, progress), float.Lerp(from.Share, end.Share, progress)))).ToOption())
                    .Map(axis => (Axis)(axis with { Notation = Notation, Unit = Unit, Name = Name }))
                : None;

        public override float Distance(Axis to)
            => to is Aligned other && Stops.Count == other.Stops.Count
                ? Stops.Zip(other.Stops, static (a, b) => float.Hypot(b.Value - a.Value, b.Share - a.Share)).Fold(Basis.Distance(other.Basis), float.Hypot)
                : float.PositiveInfinity;

        public override Option<Axis> WithDomain(AxisRange range)
            => Basis.WithDomain(range).Bind(axis => Validated(axis, Stops.Map(stop => (axis.Value(Basis.Fraction(stop.Value)), stop.Share))).ToOption())
                .Map(axis => (Axis)(axis with { Notation = Notation, Unit = Unit, Name = Name }));

        public override Seq<(float Value, bool Major)> Ticks(float least)
            => Separated(toSeq(Basis.Ticks(least).OrderBy(static tick => tick.Value)), least);

        internal override Span<float> Fractions(Span<float> values) => Basis.Fractions(values).Projected(_forward, static (curve, value) => (float)curve.Interpolate(value));

        internal override Span<float> Values(Span<float> fractions) => Basis.Values(fractions.Projected(_inverse, static (curve, share) => (float)curve.Interpolate(share)));

        internal override Func<float, string> Formatter(QuantityFormat format, float least = Resolution) => (Basis with { Notation = Notation }).Formatter(format, least);
        internal override float Snapped(float value, int steps, float least) => Basis.Snapped(value, steps, least);
    }

    public sealed record Warped(AxisRange Domain, Func<float, float> Forward, Func<float, float> Inverse) : Axis(Domain) {
        public override Seq<(float Value, bool Major)> Ticks(float least) {
            int divisions = int.Max(1, int.CreateSaturating(Math.Floor(1d / MinimumShare(least))));
            return Separated(toSeq(Lattice(0d, divisions).Select(index => Snapped(Value((float)(index / divisions)), 0, least)).Distinct().Order()
                .Select(static at => (Value: at, Major: true))), least);
        }

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Nice(MathF.Abs(Value(Fraction(value) + least) - value)).Map(static held => held.Step));

        private protected override void Transformed(Span<double> values, Span<double> room) => Applied(values, Forward);

        private protected override void Restored(Span<double> values, Span<double> room) => Applied(values, Inverse);

        private static void Applied(Span<double> values, Func<float, float> map) => values.Projected(map, static (project, value) => (double)project((float)value));
    }

    public sealed record Periodic(AxisRange Domain, int Grid, int Snap) : Axis(Domain) {
        public override Seq<(float Value, bool Major)> Ticks(float least) {
            int divisions = Grid <= 0 ? 1 : (from divisor in Enumerable.Range(1, int.CreateSaturating(Math.Sqrt(Grid)))
                                             where Grid % divisor is 0
                                             from candidate in Seq(divisor, Grid / divisor)
                                             where 1d / candidate >= MinimumShare(least)
                                             select candidate).DefaultIfEmpty(1).Max();
            return toSeq(Range(0, divisions)).Map(index => (Value: Samples.Canonical(float.Lerp(Domain.From, Domain.To, index / (float)divisions)), Major: true));
        }

        internal override float Snapped(float value, int steps, float least)
            => Snap > 0 ? Value((float)(Euclid.Modulus(Math.Round((double)Fraction(value) * Snap, MidpointRounding.ToEven) + steps, Snap) / Snap)) : value;
    }

    private const float Resolution = 0.01f;
    private const float Beyond = 1e3f;
    private const double Densest = 1e6d;
    internal const int Pocket = 16;

    private static readonly Seq<(int Mantissa, int Shift, int Divisions)> s_decade = [(1, 0, 5), (2, 0, 4), (5, 0, 5), (1, 1, 5)];

    public AxisRange Domain { get; private protected init; }
    public Option<Notation> Notation { get; init; }
    public Option<string> Unit { get; init; }
    public Option<string> Name { get; init; }

    private Axis(AxisRange domain, Option<Notation> notation = default) => (Domain, Notation) = (domain, notation);

    public int Decimals
        => Notation.Bind(static quantity => quantity is Notation.Number number ? Some(number.Decimals) : None)
            .IfNone(() => Interval(Resolution).Map(static held => held.Places).IfNone(0));

    internal float Bandwidth => Bands.Map(static band => (float)band.Padding.Complement).IfNone(1f);

    internal Option<Band> Bands => Underlying is Band band ? Some(band) : None;

    private Axis Underlying => this is Aligned aligned ? aligned.Basis.Underlying : this;

    private protected float Quantum {
        get {
            float largest = float.Abs(float.MaxMagnitude(Domain.From, Domain.To));
            return largest - float.BitDecrement(largest);
        }
    }

    private protected double Depth {
        get {
            Span<double> ends = [Domain.From, Domain.To];
            Transformed(ends, stackalloc double[2]);
            return Math.Abs(ends[1] - ends[0]);
        }
    }

    // --- [DOMAINS]

    public static Func<Reach, Fin<Axis>> Over(Scale scale) => reach => Curved(scale, reach).Map(axis => axis with { Notation = scale.Notation });

    private static Fin<Axis> Curved(Scale scale, Reach reach) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        Option<AxisRange> stated = AxisRange.Validated((float)low, (float)high).ToOption();
        AxisRange Domain() => stated.IfNone(() => reach.Rounded);
        return scale.Curve switch {
            ScaleCurve.Linear => new Linear(Domain()),
            ScaleCurve.Power { Exponent: var exponent } => Factor.Validated((float)exponent).Map(power => (Axis)new Linear(Domain()) { Exponent = power }),
            ScaleCurve.Log { Base: var radix } => Log.Validated(stated
                .IfNone(() => reach.Positive.Bind(range => Powers(range, (float)radix)).IfNone(new AxisRange(1f, (float)radix))), (float)radix)
                .Map(static log => (Axis)log),
            ScaleCurve.SymmetricLog { Threshold: var threshold } => Factor.Validated((float)threshold)
                .Map(constant => (Axis)new SymLog(Domain()) { Constant = constant }),
            ScaleCurve.Periodic { Period: var period } => from domain in AxisRange.Validated((float)scale.Origin, (float)(scale.Origin + period))
                                                          let divisions = scale.Step switch {
                                                              > 0d and var step => int.CreateSaturating(double.Round(period / step, MidpointRounding.ToEven)),
                                                              _ => 0,
                                                          }
                                                          select (Axis)new Periodic(domain, divisions, divisions),
        };
    }

    private static Option<AxisRange> Powers(AxisRange range, float @base) {
        double low = Math.Floor(Power(range.Low, @base, 1d));
        double high = Math.Ceiling(Power(range.High, @base, 1d));
        return AxisRange.Validated((float)Math.Max(float.Epsilon, Math.Pow(@base, low)), (float)Math.Min(float.MaxValue, Math.Pow(@base, double.Max(low + 1d, high)))).ToOption();
    }

    private static double Power(float value, double radix, double reference) {
        double exponent = Math.Log(value / reference, radix);
        double integer = double.Round(exponent, MidpointRounding.ToEven);
        return (float)(reference * Math.Pow(radix, integer)) == value ? integer : exponent;
    }

    public bool Compatible(Axis other)
        => SameUnit(Unit, other.Unit)
           && (Notation.Bind(static notation => notation.UnitInfo), other.Notation.Bind(static notation => notation.UnitInfo))
               .Apply(static (left, right) => left.QuantityInfo.QuantityType == right.QuantityInfo.QuantityType).As().IfNone(static () => true)
           && (Underlying, other.Underlying) switch {
               (Linear, Linear) or (SymLog, SymLog) or (Log, Log) or (Warped, Warped) => true,
               (Time left, Time right) => left.Origin == right.Origin,
               (Periodic left, Periodic right) => float.Abs(left.Domain.Span) == float.Abs(right.Domain.Span),
               (Band left, Band right) => left.Labels == right.Labels,
               _ => false,
           };

    internal static bool SameUnit(Option<string> left, Option<string> right)
        => left.Match(Some: unit => right.Exists(value => string.Equals(unit, value, StringComparison.OrdinalIgnoreCase)), None: () => right.IsNone);

    public virtual Option<Axis> WithDomain(AxisRange range) => Some(this with { Domain = range });

    public virtual Option<Axis> Toward(Axis to, float progress) => Some(to with { Domain = Domain }).Filter(same => same == this).Bind(_ => Domain.Toward(to.Domain, progress)).Bind(WithDomain);

    public virtual float Distance(Axis to) => Domain.Distance(to.Domain);

    // --- [PROJECTION]

    public float Fraction(float value) => Fractions([value])[0];

    public float Value(float fraction) => Values([fraction])[0];

    internal virtual Span<float> Fractions(Span<float> values)
        => Converted(values, static (axis, wide, room) => {
            axis.Transformed(wide, room);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Subtract(wide, start, wide);
            TensorPrimitives.Divide(wide, depth, wide);
        });

    internal virtual Span<float> Values(Span<float> fractions)
        => Converted(fractions, static (axis, wide, room) => {
            axis.Transformed(wide[^2..], room);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Multiply(wide, depth, wide);
            TensorPrimitives.Add(wide, start, wide);
            axis.Restored(wide[..^2], room);
        });

    private Span<float> Converted(Span<float> values, Action<Axis, Span<double>, Span<double>> map) {
        int width = values.Length + 2;
        using SpanOwner<double> rented = SpanOwner<double>.Allocate(width > Pocket ? 2 * width : 0);
        Span<double> room = width > Pocket ? rented.Span : stackalloc double[2 * Pocket];
        Span<double> wide = room[..width];
        TensorPrimitives.ConvertTruncating(values, wide);
        (wide[^2], wide[^1]) = (Domain.From, Domain.To);
        map(this, wide, room.Slice(width, width));
        TensorPrimitives.ConvertTruncating(wide[..^2], values);
        return values;
    }

    private protected virtual void Transformed(Span<double> values, Span<double> room) { }

    private protected virtual void Restored(Span<double> values, Span<double> room) { }

    internal void Wrapped(Span<float> fractions) {
        if (Underlying is not Periodic) return;
        using SpanOwner<float> rented = SpanOwner<float>.Allocate(fractions.Length > Pocket ? fractions.Length : 0);
        Span<float> room = fractions.Length > Pocket ? rented.Span : stackalloc float[Pocket];
        Span<float> floors = room[..fractions.Length];
        TensorPrimitives.Floor(fractions, floors);
        TensorPrimitives.Subtract(fractions, floors, fractions);
    }

    internal float Delta(float from, float to) => Underlying is Periodic ? (float)double.Ieee754Remainder((double)to - from, Domain.Span) : to - from;

    internal float Constrained(float value) => Underlying is Periodic periodic ? periodic.Value(Euclid.Modulus(periodic.Fraction(value), 1f)) : float.Clamp(value, Domain.Low, Domain.High);

    internal bool Contains(AxisRange band, float value)
        => band.Contains(Underlying is Periodic ? (float)(band.Low + Euclid.Modulus((double)value - band.Low, Math.Abs(Domain.Span))) : value);

    internal (float Low, float High)[] Spans(float from, float to) {
        Span<float> ends = Fractions([from, to]);
        return Covered(ends[0], ends[1]);
    }

    internal (float Low, float High)[] Covered(float start, float end)
        => Underlying is Periodic ? (MathF.Abs(end - start), Euclid.Modulus(start, 1f), Euclid.Modulus(end, 1f)) switch {
            (float.NaN, _, _) => [],
            ( >= 1f, _, _) => [(0f, 1f)],
            (_, var from, var to) when from <= to => [(from, to)],
            (_, var from, > 0f and var to) => [(from, 1f), (0f, to)],
            (_, var from, _) => [(from, 1f)],
        } : float.IsNaN(start) || float.IsNaN(end) ? [] : [(Bounded(float.Min(start, end)), Bounded(float.Max(start, end)))];

    internal static float Bounded(float fraction)
        => fraction switch {
            float.PositiveInfinity => Beyond,
            float.NegativeInfinity => -Beyond,
            _ => fraction,
        };

    // --- [TICKS]

    public abstract Seq<(float Value, bool Major)> Ticks(float least);

    internal Seq<(float Value, bool Major, float Share)> Placed(Option<Seq<(float Value, bool Major)>> stated, float least) {
        Seq<(float Value, bool Major)> ticks = toSeq(stated.IfNone(() => Ticks(least)).Filter(tick => Domain.Contains(tick.Value))
            .GroupBy(static tick => Samples.Canonical(tick.Value)).Select(static at => (Value: at.Key, Major: at.Any(static tick => tick.Major)))).Strict();
        float[] shares = [.. ticks.Map(static tick => tick.Value)];
        Fractions(shares);
        return ticks.Map((tick, index) => (tick.Value, tick.Major, Share: shares[index]))
            .Filter(static held => float.IsFinite(held.Share)).Strict();
    }

    private protected Seq<(float Value, bool Major)> RegularTicks(float least)
        => (from nice in Interval(least)
            let divisions = nice.Step / nice.Divisions >= Quantum && Math.Abs((double)Domain.Span) * nice.Divisions / nice.Step < Densest - 2d ? nice.Divisions : 1
            let minor = nice.Step / divisions
            let first = Math.Ceiling(((double)Domain.Low + float.BitDecrement(Domain.Low)) / (2d * minor))
            let last = Math.Floor(((double)Domain.High + float.BitIncrement(Domain.High)) / (2d * minor))
            select toSeq(from rank in Lattice(double.Max(first, Math.Floor(Domain.Low / minor) - 1d), double.Min(last, Math.Ceiling(Domain.High / minor) + 1d))
                         let value = Samples.Canonical((float)(rank * minor))
                         where Domain.Contains(value)
                         select (Value: value, Major: rank % divisions is 0d)).Strict()).IfNone([]);

    private protected static IEnumerable<double> Lattice(double first, double last)
        => Enumerable.Range(0, last - first is >= 0d and <= Densest and var count ? (int)count + 1 : 0).Select(offset => first + offset);

    private protected Seq<(float Value, bool Major)> Separated(Seq<(float Value, bool Major)> ticks, float least) {
        float[] shares = [.. ticks.Map(static tick => tick.Value)];
        Fractions(shares);
        float distance = (float)MinimumShare(least);
        return ticks.Fold((Last: float.NegativeInfinity, Ticks: Seq<(float Value, bool Major)>(), Index: 0), (state, tick) => {
            float at = MathF.CopySign(1f, Domain.Span) * shares[state.Index];
            return tick.Major && at - state.Last >= distance
                ? (at, state.Ticks.Add(tick), state.Index + 1)
                : (state.Last, tick.Major ? state.Ticks : state.Ticks.Add(tick), state.Index + 1);
        }).Ticks;
    }

    private protected Option<(double Step, int Divisions, int Places)> Interval(float least)
        => Nice(double.Max(MinimumShare(least) * Math.Abs(Domain.Span), Quantum));

    internal static Option<(double Step, int Divisions, int Places)> Nice(double least)
        => Some(Math.Floor(Math.Log10(least))).Filter(double.IsFinite).Map(static held => (int)held)
            .Bind(decade => s_decade.Map(row => (Step: row.Mantissa * Math.Pow(10d, int.Max(0, decade + row.Shift)) / Math.Pow(10d,
                int.Max(0, -decade - row.Shift)), row.Divisions, Places: int.Max(0, -decade - row.Shift)))
               .Find(held => double.IsFinite(held.Step) && (held.Step >= least || (float)held.Step == (float)least)));

    private protected static double MinimumShare(float least) => double.Clamp(double.MinNumber(least, 1d), 1d / Densest, 1d);

    internal bool Resolves(float pixels) => float.Abs(Domain.Span) >= pixels * Quantum;

    internal virtual float Snapped(float value, int steps, float least) {
        Seq<(float Value, bool Major, float Share)> ticks = Placed(None, least);
        float at = Fraction(Constrained(value));
        return ticks.IsEmpty ? Constrained(value) : Picked();

        float Picked() {
            Span<float> apart = [.. ticks.Map(tick => tick.Share - at)];
            int closest = TensorPrimitives.IndexOfMinMagnitude<float>(apart);
            long target = closest + (long)steps * MathF.Sign(Domain.Span);
            return ticks[(int)long.Clamp(target, 0, ticks.Count - 1)].Value;
        }
    }

    private protected float Rounded(float value, int steps, Option<double> step)
        => step.Map(held => Constrained((float)((Math.Round(value / held, MidpointRounding.ToEven) + (double)steps * MathF.Sign(Domain.Span)) * held))).IfNone(value);

    // --- [TEXT]

    public string Spoken(float value, QuantityFormat format) => Formatter(format)(value);

    public Fin<float> Parsed(AxisRange band, float current, string text, QuantityFormat format)
        => from read in format.Read(Notation.IfNone(() => new Notation.Number(Decimals)), current, text)
           let parsed = (float)read
           from _ in Fault.Unless(Contains(band, parsed), SkiaReason.Range, parsed)
           select parsed;

    internal virtual Func<float, string> Formatter(QuantityFormat format, float least = Resolution) {
        string pattern = Pattern(Interval(least).Map(static held => held.Places).IfNone(Decimals));
        return Notation.Match<Func<float, string>>(
            Some: quantity => value => format.Write(quantity, Samples.Canonical(value)),
            None: () => value => ((double)Samples.Canonical(value)).ToString(pattern, format.Culture));
    }

    private protected static string Pattern(int places) => $"#,0.{new string('#', places)};;0";
}
