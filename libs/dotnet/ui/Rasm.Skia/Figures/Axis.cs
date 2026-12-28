using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using NodaTime;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class AxisRange : IInterpolated<AxisRange> {
    public static AxisRange Unit { get; } = new(0f, 1f);

    public float From { get; }
    public float To { get; }

    public static Seq<Lens<AxisRange, float>> Ends { get; } = [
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

    public (float Low, float High) Widened(float share) {
        double margin = float.IsFinite(share) ? Math.Abs((double)To - From) * float.Max(share, 0f) : 0d;
        return ((float)double.Max(-float.MaxValue, Low - margin), (float)double.Min(float.MaxValue, High + margin));
    }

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

public closed record Axis : IInterpolated<Axis> {
    public sealed record Continuous : Axis {
        public Scale Scale { get; }

        internal Continuous(AxisRange domain, Scale scale) : base(domain) => Scale = scale;

        public Continuous(AxisRange domain) : this(domain, Scale.Free) { }

        public Continuous(AxisRange domain, Notation notation) : this(domain, Scale.Of(notation)) { }

        [MethodShape]
        public static Fin<Continuous> Validated(AxisRange domain, Scale scale)
            => Fault.Unless(Places(domain, scale.Curve), SkiaReason.Range, (domain, scale.Curve)).Map(_ => new Continuous(domain, scale));

        private static bool Places(AxisRange domain, ScaleCurve curve)
            => curve.Warped(domain.To) - curve.Warped(domain.From) is not 0d and > double.NegativeInfinity and < double.PositiveInfinity
                && (curve is not ScaleCurve.Periodic { Period: var period } || Precision.AlmostEqualRelative(float.Abs(domain.Span), period, 1e-6d));

        public override Option<Notation> Notation => Scale.Notation;

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Scale).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<Tick> Ticks(float least) => new ScaleTicks(this, Scale).Ticks(least);

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => new ScaleTicks(this, Scale).Written(format, least);

        internal override float Snapped(float value, int steps, float least)
            => Scale.Curve is ScaleCurve.Log or ScaleCurve.SymmetricLog ? base.Snapped(value, steps, least) : new ScaleTicks(this, Scale).Snapped(value, steps, least);

        private protected override void Warp(Span<double> values) {
            if (Scale.Curve is ScaleCurve.Log) TensorPrimitives.Max(values, 0d, values);
            Scale.Curve.Warp(values);
        }

        private protected override void Unwarp(Span<double> warped) => Scale.Curve.Unwarp(warped);
    }

    public sealed record Band : Axis {
        public Seq<string> Labels { get; }
        public Fraction Padding { get; }

        private Band(AxisRange domain, Seq<string> labels, Fraction padding) : base(domain) => (Labels, Padding) = (labels, padding);

        [MethodShape]
        public static Fin<Band> Validated(Seq<string> labels, Fraction padding) => AxisRange.Validated(-0.5f, labels.Count - 0.5f).Map(domain => new Band(domain, labels, padding));

        public static Func<DataExtent, Fin<Axis>> Over(Seq<string> labels, Fraction padding) => _ => Validated(labels, padding).Map(static band => (Axis)band);

        public override Seq<Tick> Ticks(float least) {
            double stride = double.Max(1d, Math.Ceiling(ScaleTicks.Share(least) * MathF.Abs(Domain.Span)));
            return toSeq(ScaleTicks.Ranks(Math.Ceiling(double.Max(0d, Domain.Low) / stride), Math.Floor(double.Min(Labels.Count - 1, Domain.High) / stride))
                .Select(index => new Tick((float)(index * stride), Major: true)));
        }

        public float Edge(float value, int steps) => float.Clamp(MathF.Round(value + 0.5f, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span), 0f, Labels.Count) - 0.5f;

        public Option<AxisRange> BandAt(float value) {
            int index = Indexed(float.Round(value, MidpointRounding.ToEven));
            float half = float.CopySign(0.5f, Domain.Span);
            return AxisRange.Validated(index - half, index + half).ToOption();
        }

        internal override float Snapped(float value, int steps, float least) => Constrained(Indexed(MathF.Round(value, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span)));

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => value => Labels[Indexed(MathF.Round(value, MidpointRounding.ToEven))];

        private protected override Fin<double> Read(string text, float current, QuantityFormat format)
            => Labels.Map(static (label, index) => (Label: label, Index: index))
                .Find(band => format.Culture.CompareInfo.Compare(band.Label, text.Trim(), CompareOptions.IgnoreCase) is 0)
                .Map(static band => (double)band.Index).ToFin(Fault.Of(SkiaReason.Missing, text));

        private int Indexed(float value) => int.Clamp(int.CreateSaturating(value), 0, Labels.Count - 1);
    }

    public sealed record Time : Axis {
        private static readonly double s_margin = NodaTime.Duration.FromDays(2 * 366).TotalSeconds;

        public Instant Origin { get; }
        public DateTimeZone Zone { get; }
        public IsoDayOfWeek WeekStart { get; init; } = IsoDayOfWeek.Monday;
        [Description("Writes a time as what has passed since the origin, in place of its local date and hour")]
        public Option<Notation> Elapsed { get; init; }

        private Time(AxisRange domain, Instant origin, DateTimeZone zone) : base(domain) => (Origin, Zone) = (origin, zone);

        [MethodShape]
        public static Fin<Time> Validated(AxisRange domain, Instant origin, DateTimeZone zone)
            => Fault.Unless(domain.Low - s_margin >= (Instant.MinValue - origin).TotalSeconds && domain.High
                + s_margin <= (Instant.MaxValue - origin).TotalSeconds, SkiaReason.Range, (domain, origin))
                .Map(_ => new Time(domain, origin, zone));

        public static Func<DataExtent, Fin<Axis>> Over(Instant origin, DateTimeZone zone) => extent => Validated(extent.Range.IfNone(AxisRange.Unit), origin, zone).Map(static time => (Axis)time);

        public override Option<Notation> Notation => Elapsed;

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Origin, Zone).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<Tick> Ticks(float least) => new CalendarTicks(this).Ticks(least);

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default)
            => Elapsed.Match(
                Some: notation => value => format.Write(notation, Samples.Canonical(value)),
                None: () => new CalendarTicks(this).Written(format, least.IfNone(Resolution)));
    }

    public sealed record Aligned : Axis {
        private readonly LinearSpline _forward;
        private readonly LinearSpline _inverse;

        public Axis Basis { get; }
        public Seq<(float Value, float Share)> Stops { get; }

        private Aligned(Axis basis, Seq<(float Value, float Share)> stops, LinearSpline forward, LinearSpline inverse) : base(basis.Domain)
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

        public override Option<Notation> Notation => Basis.Notation;

        public override Option<Axis> Toward(Axis to, float progress)
            => to is Aligned other && Stops.Count == other.Stops.Count
                ? Basis.Toward(other.Basis, progress).Bind(axis => Validated(axis, Stops.Zip(other.Stops, (from, end) =>
                    (float.Lerp(from.Value, end.Value, progress), float.Lerp(from.Share, end.Share, progress)))).ToOption())
                    .Map(axis => (Axis)(axis with { Unit = Unit, Name = Name }))
                : None;

        public override float Distance(Axis to)
            => to is Aligned other && Stops.Count == other.Stops.Count
                ? Stops.Zip(other.Stops, static (a, b) => float.Hypot(b.Value - a.Value, b.Share - a.Share)).Fold(Basis.Distance(other.Basis), float.Hypot)
                : float.PositiveInfinity;

        public override Option<Axis> WithDomain(AxisRange range)
            => Basis.WithDomain(range).Bind(axis => Validated(axis, Stops.Map(stop => (axis.Value(Basis.Fraction(stop.Value)), stop.Share))).ToOption())
                .Map(axis => (Axis)(axis with { Unit = Unit, Name = Name }));

        public override Seq<Tick> Ticks(float least)
            => Separated(toSeq(Basis.Ticks(least).OrderBy(static tick => tick.Value)), least);

        internal override Span<float> Fractions(Span<float> values) => Basis.Fractions(values).Projected(_forward, static (curve, value) => (float)curve.Interpolate(value));

        internal override Span<float> Values(Span<float> fractions) => Basis.Values(fractions.Projected(_inverse, static (curve, share) => (float)curve.Interpolate(share)));

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => Basis.Formatter(format, least);

        internal override float Snapped(float value, int steps, float least) => Basis.Snapped(value, steps, least);

        private protected override Fin<double> Read(string text, float current, QuantityFormat format) => Basis.Read(text, current, format);
    }

    public sealed record Custom(AxisRange Domain, Func<float, float> Forward, Func<float, float> Inverse) : Axis(Domain) {
        public Scale Scale { get; init; } = Scale.Free;

        public override Option<Notation> Notation => Scale.Notation;

        public override Seq<Tick> Ticks(float least) {
            int divisions = int.Max(1, int.CreateSaturating(Math.Floor(1d / ScaleTicks.Share(least))));
            return Separated(toSeq(ScaleTicks.Ranks(0d, divisions).Select(index => Snapped(Value((float)(index / divisions)), 0, least)).Distinct().Order()
                .Select(static at => new Tick(at, Major: true))), least);
        }

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => new ScaleTicks(this, Scale).Written(format, least);

        internal override float Snapped(float value, int steps, float least)
            => Rounded(value, steps, ScaleTicks.Nice(MathF.Abs(Value(Fraction(value) + least) - value)).Map(static held => held.Step));

        private protected override void Warp(Span<double> values) => Applied(values, Forward);

        private protected override void Unwarp(Span<double> warped) => Applied(warped, Inverse);

        private static void Applied(Span<double> values, Func<float, float> map) => values.Projected(map, static (project, value) => (double)project((float)value));
    }

    private const float Beyond = 1e3f;
    internal const float Resolution = 0.01f;
    internal const int Pocket = 16;

    public AxisRange Domain { get; private protected init; }
    public Option<string> Unit { get; init; }
    public Option<string> Name { get; init; }

    private Axis(AxisRange domain) => Domain = domain;

    public static implicit operator Axis(AxisRange domain) => new Continuous(domain);

    public virtual Option<Notation> Notation => None;

    public bool Periodic => Underlying is Continuous { Scale.Curve: ScaleCurve.Periodic };

    public float Bandwidth => Bands.Map(static band => (float)band.Padding.Complement).IfNone(1f);

    public Option<Band> Bands => Underlying is Band band ? Some(band) : None;

    private Axis Underlying => this is Aligned aligned ? aligned.Basis.Underlying : this;

    internal float Quantum {
        get {
            float largest = float.Abs(float.MaxMagnitude(Domain.From, Domain.To));
            return largest - float.BitDecrement(largest);
        }
    }

    internal double Depth {
        get {
            Span<double> ends = [Domain.From, Domain.To];
            Warp(ends);
            return Math.Abs(ends[1] - ends[0]);
        }
    }

    // --- [DOMAINS]

    [Description("Shows the usual range of the scale, or its limits, else the extent of the data out to round values of the shown unit")]
    public static Func<DataExtent, Fin<Axis>> Over(Scale scale)
        => extent => ScaleTicks.Domain(scale, extent).Bind(domain => Continuous.Validated(domain, scale)).Map(static axis => (Axis)axis);

    public bool Compatible(Axis other)
        => SameUnit(Unit, other.Unit)
           && (Notation, other.Notation).Apply(static (left, right) => left.Stored == right.Stored
               && (left.UnitInfo, right.UnitInfo).Apply(static (one, two) => one.QuantityInfo.QuantityType == two.QuantityInfo.QuantityType).As().IfNone(static () => true)).As().IfNone(static () => true)
           && (Underlying, other.Underlying) switch {
               (Continuous { Scale.Curve: ScaleCurve.Periodic { Period: var left } }, Continuous { Scale.Curve: ScaleCurve.Periodic { Period: var right } }) => left == right,
               (Continuous left, Continuous right) => !left.Periodic && !right.Periodic,
               (Custom, Custom) => true,
               (Time left, Time right) => left.Origin == right.Origin,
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
        => Converted(values, static (axis, wide) => {
            axis.Warp(wide);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Subtract(wide, start, wide);
            TensorPrimitives.Divide(wide, depth, wide);
        });

    internal virtual Span<float> Values(Span<float> fractions)
        => Converted(fractions, static (axis, wide) => {
            axis.Warp(wide[^2..]);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Multiply(wide, depth, wide);
            TensorPrimitives.Add(wide, start, wide);
            axis.Unwarp(wide[..^2]);
        });

    private Span<float> Converted(Span<float> values, Action<Axis, Span<double>> map) {
        int width = values.Length + 2;
        using SpanOwner<double> rented = SpanOwner<double>.Allocate(width > Pocket ? width : 0);
        Span<double> room = width > Pocket ? rented.Span : stackalloc double[Pocket];
        Span<double> wide = room[..width];
        TensorPrimitives.ConvertTruncating(values, wide);
        (wide[^2], wide[^1]) = (Domain.From, Domain.To);
        map(this, wide);
        TensorPrimitives.ConvertTruncating(wide[..^2], values);
        return values;
    }

    private protected virtual void Warp(Span<double> values) { }

    private protected virtual void Unwarp(Span<double> warped) { }

    internal void Wrapped(Span<float> fractions) {
        if (Periodic) _ = fractions.Projected(1f, static (turn, share) => share - turn * float.Floor(share));
    }

    internal float Delta(float from, float to) => Periodic ? (float)double.Ieee754Remainder((double)to - from, Domain.Span) : to - from;

    internal float Constrained(float value) => Periodic ? Underlying.Value(Euclid.Modulus(Underlying.Fraction(value), 1f)) : float.Clamp(value, Domain.Low, Domain.High);

    public bool Contains(AxisRange band, float value)
        => band.Contains(Periodic ? (float)(band.Low + Euclid.Modulus((double)value - band.Low, Math.Abs(Domain.Span))) : value);

    internal (float Low, float High)[] Spans(float from, float to) {
        Span<float> ends = Fractions([from, to]);
        return Covered(ends[0], ends[1]);
    }

    internal (float Low, float High)[] Covered(float start, float end)
        => Periodic ? (MathF.Abs(end - start), Euclid.Modulus(start, 1f), Euclid.Modulus(end, 1f)) switch {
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

    [Description("Ticks with their labelled ones at least this share of the axis apart")]
    public abstract Seq<Tick> Ticks(float least);

    internal Seq<(float Value, bool Major, float Share)> Placed(Option<Seq<Tick>> stated, float least) {
        Seq<Tick> ticks = toSeq(stated.IfNone(() => Ticks(least)).Filter(tick => Domain.Contains(tick.Value))
            .GroupBy(static tick => Samples.Canonical(tick.Value)).Select(static at => new Tick(at.Key, at.Any(static tick => tick.Major)))).Strict();
        float[] shares = [.. ticks.Map(static tick => tick.Value)];
        Fractions(shares);
        return ticks.Map((tick, index) => (tick.Value, tick.Major, Share: shares[index]))
            .Filter(static held => float.IsFinite(held.Share)).Strict();
    }

    internal Seq<Tick> Separated(Seq<Tick> ticks, float least) {
        float[] shares = [.. ticks.Map(static tick => tick.Value)];
        Fractions(shares);
        float distance = (float)ScaleTicks.Share(least);
        return ticks.Fold((Last: float.NegativeInfinity, Ticks: Seq<Tick>(), Index: 0), (state, tick) => {
            float at = MathF.CopySign(1f, Domain.Span) * shares[state.Index];
            return tick.Major && at - state.Last >= distance
                ? (at, state.Ticks.Add(tick), state.Index + 1)
                : (state.Last, tick.Major ? state.Ticks : state.Ticks.Add(tick), state.Index + 1);
        }).Ticks;
    }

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

    internal float Rounded(float value, int steps, Option<double> step, double origin = 0d)
        => step.Map(held => Constrained((float)(origin
            + (Math.Round((value - origin) / held, MidpointRounding.ToEven) + (double)steps * MathF.Sign(Domain.Span)) * held))).IfNone(value);

    // --- [TEXT]

    public string Spoken(float value, QuantityFormat format) => Formatter(format)(value);

    public Fin<float> Parsed(AxisRange band, float current, string text, QuantityFormat format)
        => from read in Read(text, current, format)
           let parsed = (float)read
           from _ in Fault.Unless(Contains(band, parsed), SkiaReason.Range, parsed)
           select parsed;

    private protected virtual Fin<double> Read(string text, float current, QuantityFormat format) => format.Read(Notation.IfNone(() => Scale.Free.Notation), current, text);

    [Description("Writes a value as precisely as ticks this share of the axis apart need, or as a readout with no share stated")]
    public abstract Func<float, string> Formatter(QuantityFormat format, Option<float> least = default);
}
