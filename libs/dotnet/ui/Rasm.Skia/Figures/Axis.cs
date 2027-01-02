using System.Globalization;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using NodaTime;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class AxisRange : IInterpolated<AxisRange> {
    public static AxisRange Unit { get; } = new(0f, 1f);

    public static Seq<Lens<AxisRange, float>> Ends { get; } = [
        Lens<AxisRange, float>.New(static range => range.From, static from => range => Validated(from, range.To).IfFail(range)),
        Lens<AxisRange, float>.New(static range => range.To, static to => range => Validated(range.From, to).IfFail(range)),
    ];

    public float From { get; }
    public float To { get; }

    public float Span => To - From;
    public float Mid => (float)(((double)From + To) / 2d);
    public float Low => float.Min(From, To);
    public float High => float.Max(From, To);

    public static Option<AxisRange> Around(float low, float high)
        => (low.CompareTo(high), low, MathF.Max(MathF.Abs(low) / 2f, float.Epsilon)) switch {
            (not 0, _, _) => Validated(low, high).ToOption(),
            (_, 0f, _) => Validated(-0.5f, 0.5f).ToOption(),
            (_, _, var half) => Validated(MathF.Max(-float.MaxValue, low - half), MathF.Min(float.MaxValue, low + half)).ToOption(),
        };

    [MethodShape]
    public static Fin<AxisRange> Validated(float from, float to) => TryCreate(from, to, out AxisRange? made, out Fault<SkiaReason>? fault) ? made : fault;

    public bool Contains(float value) => value >= Low && value <= High;

    public Option<AxisRange> Scaled(float from, float to, float factor)
        => Factor.Validated(factor).ToOption()
            .Bind(scale => Validated((float)(to + ((double)From - from) * (float)scale), (float)(to + ((double)To - from) * (float)scale)).ToOption());

    public (float Low, float High) Widened(float share) {
        double margin = float.IsFinite(share) ? Math.Abs((double)To - From) * float.Max(share, 0f) : 0d;
        return ((float)double.Max(-float.MaxValue, Low - margin), (float)double.Min(float.MaxValue, High + margin));
    }

    public Option<AxisRange> Shifted(float delta) => Validated(From + delta, To + delta).ToOption();
    public Option<AxisRange> Toward(AxisRange to, float progress) => Validated(float.Lerp(From, to.From, progress), float.Lerp(To, to.To, progress)).ToOption();
    public float Distance(AxisRange to) => float.Hypot(to.From - From, to.To - To);

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float from, ref float to) {
        (from, to) = (Samples.Canonical(from), Samples.Canonical(to));
        validationError = float.IsFinite(from) && float.IsFinite(to) && float.IsFinite(to - from)
            && from.CompareTo(to) is not 0
            ? null : Fault.Of(SkiaReason.Range, (from, to));
    }
}

public closed record Axis : IInterpolated<Axis> {
    public sealed record Continuous : Axis {
        public Scale Scale { get; }
        public Option<(Func<float, float> Forward, Func<float, float> Inverse)> Mapping { get; init; }

        internal Continuous(AxisRange domain, Scale scale) : base(domain) => Scale = scale;
        public Continuous(AxisRange domain) : this(domain, Scale.Free) { }
        public Continuous(AxisRange domain, Notation notation) : this(domain, Scale.Of(notation)) { }

        public override Option<Notation> Notation => Scale.Notation;

        [MethodShape]
        public static Fin<Continuous> Validated(AxisRange domain, Scale scale)
            => Fault.Unless(Places(domain, scale.Curve), SkiaReason.Range, (domain, scale.Curve)).Map(_ => new Continuous(domain, scale));

        public override Option<Axis> WithDomain(AxisRange range) => Places(range, Scale.Curve) ? base.WithDomain(range) : None;
        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => new ScaleTicks(this).Written(format, least);

        internal override float Snapped(float value, int steps, float least)
            => Mapping.IsSome ? Rounded(value, steps, ScaleTicks.Nice(MathF.Abs(Value(Fraction(value) + least) - value)).Map(static nice => nice.Step))
                : Scale.Curve is ScaleCurve.Log or ScaleCurve.SymmetricLog ? base.Snapped(value, steps, least)
                : new ScaleTicks(this).Snapped(value, steps, least);

        private protected override Seq<Tick> Marked(float least) => new ScaleTicks(this).Ticks(least);

        private protected override void Warp(Span<double> values) {
            if (Scale.Curve is ScaleCurve.Log) TensorPrimitives.Max(values, 0d, values);
            Scale.Curve.Warp(values);
            Applied(values, Mapping.Map(static held => held.Forward));
        }

        private protected override void Unwarp(Span<double> warped) {
            Applied(warped, Mapping.Map(static held => held.Inverse));
            Scale.Curve.Unwarp(warped);
        }

        private static bool Places(AxisRange domain, ScaleCurve curve)
            => curve.Warped(domain.To) - curve.Warped(domain.From) is not 0d and > double.NegativeInfinity and < double.PositiveInfinity
                && (curve is not ScaleCurve.Periodic { Period: var period } || Precision.AlmostEqualRelative(float.Abs(domain.Span), period, 1e-6d));

        private static void Applied(Span<double> values, Option<Func<float, float>> map) {
            foreach (Func<float, float> held in map.ToSeq()) values.Projected(held, static (project, value) => (double)project((float)value));
        }
    }

    public sealed record Band : Axis {
        public Seq<string> Labels { get; }
        public Fraction Padding { get; }

        private Band(AxisRange domain, Seq<string> labels, Fraction padding) : base(domain) => (Labels, Padding) = (labels, padding);

        [MethodShape]
        public static Fin<Band> Validated(Seq<string> labels, Fraction padding) => AxisRange.Validated(-0.5f, labels.Count - 0.5f).Map(domain => new Band(domain, labels, padding));

        public float Edge(float value, int steps) => float.Clamp(MathF.Round(value + 0.5f, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span), 0f, Labels.Count) - 0.5f;

        public Option<AxisRange> BandAt(float value) {
            int index = Indexed(value);
            float half = float.CopySign(0.5f, Domain.Span);
            return AxisRange.Validated(index - half, index + half).ToOption();
        }

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default) => value => Labels[Indexed(value)];

        internal override float Snapped(float value, int steps, float least) => Constrained(Indexed(value, steps));

        private protected override Seq<Tick> Marked(float least) {
            double stride = double.Max(1d, Math.Ceiling(ScaleTicks.Share(least) * MathF.Abs(Domain.Span)));
            return toSeq(ScaleTicks.Ranks(Math.Ceiling(double.Max(0d, Domain.Low) / stride), Math.Floor(double.Min(Labels.Count - 1, Domain.High) / stride))
                .Select(index => new Tick((float)(index * stride), Major: true)));
        }

        private protected override Fin<double> Read(string text, float current, QuantityFormat format) {
            string sought = text.Trim();
            return Labels.Choose((index, label) => format.Culture.CompareInfo.Compare(label, sought, CompareOptions.IgnoreCase) is 0 ? Some((double)index) : None)
                .Head.ToFin(Fault.Of(SkiaReason.Missing, text));
        }

        private int Indexed(float value, int steps = 0)
            => int.Clamp(int.CreateSaturating(float.Round(value, MidpointRounding.ToEven) + steps * float.Sign(Domain.Span)), 0, Labels.Count - 1);
    }

    public sealed record Time : Axis {
        private static readonly double s_margin = NodaTime.Duration.FromDays(2 * 366).TotalSeconds;

        public Instant Origin { get; }
        public DateTimeZone Zone { get; }
        public Option<IsoDayOfWeek> WeekStart { get; init; }
        public Option<CalendarSystem> Calendar { get; init; }
        public Option<Notation> Elapsed { get; init; }

        private Time(AxisRange domain, Instant origin, DateTimeZone zone) : base(domain) => (Origin, Zone) = (origin, zone);

        public override Option<Notation> Notation => Elapsed;

        [MethodShape]
        public static Fin<Time> Validated(AxisRange domain, Instant origin, DateTimeZone zone)
            => Fault.Unless(Places(domain, origin), SkiaReason.Range, (domain, origin)).Map(_ => new Time(domain, origin, zone));

        private static bool Places(AxisRange domain, Instant origin)
            => domain.Low - s_margin >= (Instant.MinValue - origin).TotalSeconds && domain.High + s_margin <= (Instant.MaxValue - origin).TotalSeconds;

        public static Func<DataExtent, Fin<Axis>> Over(Instant origin, DateTimeZone zone) => extent => Validated(extent.Range.IfNone(AxisRange.Unit), origin, zone).Map(static time => (Axis)time);

        public override Option<Axis> WithDomain(AxisRange range) => Places(range, Origin) ? base.WithDomain(range) : None;
        public float At(Instant moment) => (float)(moment - Origin).TotalSeconds;
        public Instant Moment(double value) => Origin + NodaTime.Duration.FromSeconds(value);

        public override Func<float, string> Formatter(QuantityFormat format, Option<float> least = default)
            => Elapsed.Match(
                Some: notation => value => format.Write(notation, Samples.Canonical(value)),
                None: () => new CalendarTicks(In(format.Culture)).Written(format, least.IfNone(Resolution)));

        internal override Time In(CultureInfo culture)
            => Calendar.IsSome && WeekStart.IsSome ? this : this with {
                WeekStart = WeekStart.IfNone(culture.DateTimeFormat.FirstDayOfWeek.ToIsoDayOfWeek()),
                Calendar = Calendar || Some(CalendarOf(culture)).Filter(held => Seq(Domain.Low - s_margin, Domain.High + s_margin)
                    .ForAll(at => Try.lift(() => Moment(at).InZone(Zone, held)).Run().IsSucc)),
            };

        internal static CalendarSystem CalendarOf(CultureInfo culture) => CalendarOf(culture.DateTimeFormat.Calendar);

        internal static CalendarSystem CalendarOf(Calendar calendar)
            => calendar switch {
                PersianCalendar => CalendarSystem.PersianAstronomical,
                HijriCalendar => CalendarSystem.IslamicBcl,
                UmAlQuraCalendar => CalendarSystem.UmAlQura,
                HebrewCalendar => CalendarSystem.HebrewCivil,
                JulianCalendar => CalendarSystem.Julian,
                _ => CalendarSystem.Iso,
            };

        private protected override Seq<Tick> Marked(float least) => new CalendarTicks(this).Ticks(least);
    }

    private const float Beyond = 1e3f;
    internal const float Resolution = 0.01f;
    internal const int Pocket = 16;

    private readonly Seq<(float Share, float Plain)> _inverse;

    public AxisRange Domain { get; private protected init; }
    public Seq<(float Plain, float Share)> Stops {
        get;
        private init {
            field = value.Strict();
            _inverse = field.Map(static stop => (stop.Share, stop.Plain)).Strict();
        }
    }
    public Option<string> Unit { get; init; }
    public Option<string> Name { get; init; }

    private Axis(AxisRange domain) => Domain = domain;

    public virtual Option<Notation> Notation => None;
    public bool Periodic => this is Continuous { Scale.Curve: ScaleCurve.Periodic };
    public float Bandwidth => Bands.Map(static band => (float)band.Padding.Complement).IfNone(1f);
    public Option<Band> Bands => this is Band band ? Some(band) : None;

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

    private Axis Plain => Stops.IsEmpty ? this : this with { Stops = [] };

    public static implicit operator Axis(AxisRange domain) => new Continuous(domain);

    internal virtual Axis In(CultureInfo culture) => this;

    // --- [DOMAINS]

    public static Func<DataExtent, Fin<Axis>> Over(Scale scale)
        => extent => ScaleTicks.Domain(scale, extent).Bind(domain => Continuous.Validated(domain, scale)).Map(static axis => (Axis)axis);

    public bool Compatible(Axis other)
        => SameUnit(Unit, other.Unit)
           && (Notation, other.Notation).Apply(static (left, right) => left.Stored == right.Stored
               && (left.UnitInfo, right.UnitInfo).Apply(static (one, two) => one.QuantityInfo.QuantityType == two.QuantityInfo.QuantityType).As().IfNone(static () => true)).As().IfNone(static () => true)
           && (this, other) switch {
               (Continuous { Scale.Curve: ScaleCurve.Periodic { Period: var left } }, Continuous { Scale.Curve: ScaleCurve.Periodic { Period: var right } }) => left == right,
               (Continuous left, Continuous right) => !left.Periodic && !right.Periodic && left.Mapping.IsSome == right.Mapping.IsSome,
               (Time left, Time right) => left.Origin == right.Origin,
               (Band left, Band right) => left.Labels == right.Labels,
               _ => false,
           };

    public virtual Option<Axis> WithDomain(AxisRange range) => Some(this with { Domain = range });

    public Fin<Axis> Aligned(Seq<(float Value, float Share)> stops) {
        Seq<(float Value, float Share)> knots = toSeq(stops.OrderBy(static stop => stop.Share)).Strict();
        float[] plain = [.. knots.Map(static stop => stop.Value)];
        Plain.Fractions(plain);
        return from valid in Fault.Unless(knots.Count >= 2 && knots.ForAll(static stop => stop.Share is >= 0f and <= 1f)
                   && TensorPrimitives.IsFiniteAll(plain), SkiaReason.Range, stops)
               from ordered in Fault.Unless(Enumerable.Range(1, knots.Count - 1).All(index =>
                   knots[index - 1].Share < knots[index].Share && plain[index - 1] < plain[index]), SkiaReason.Order, stops)
               select this with { Stops = knots.Map((knot, index) => (plain[index], knot.Share)) };
    }

    public Option<Axis> Toward(Axis to, float progress)
        => from same in Some(to with { Domain = Domain, Stops = Stops }).Filter(held => held == this && Stops.Count == to.Stops.Count)
           from domain in Domain.Toward(to.Domain, progress)
           from moved in WithDomain(domain)
           select moved with {
               Stops = Stops.Zip(to.Stops, (start, end) => (float.Lerp(start.Plain, end.Plain, progress), float.Lerp(start.Share, end.Share, progress))),
           };

    public float Distance(Axis to)
        => Stops.Count == to.Stops.Count
            ? Stops.Zip(to.Stops, static (start, end) => float.Hypot(end.Plain - start.Plain, end.Share - start.Share)).Fold(Domain.Distance(to.Domain), float.Hypot)
            : float.PositiveInfinity;

    internal static bool SameUnit(Option<string> left, Option<string> right)
        => left.Match(Some: unit => right.Exists(value => string.Equals(unit, value, StringComparison.OrdinalIgnoreCase)), None: () => right.IsNone);

    // --- [PROJECTION]

    public float Fraction(float value) => Fractions([value])[0];
    public float Value(float fraction) => Values([fraction])[0];

    public bool Contains(AxisRange band, float value)
        => band.Contains(Periodic ? (float)(band.Low + Euclid.Modulus((double)value - band.Low, Math.Abs(Domain.Span))) : value);

    internal Span<float> Fractions(Span<float> values)
        => Shifted(Stops, Converted(values, static (axis, wide) => {
            axis.Warp(wide);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Subtract(wide, start, wide);
            TensorPrimitives.Divide(wide, depth, wide);
        }));

    internal Span<float> Values(Span<float> fractions)
        => Converted(Shifted(_inverse, fractions), static (axis, wide) => {
            axis.Warp(wide[^2..]);
            (double start, double depth) = (wide[^2], wide[^1] - wide[^2]);
            TensorPrimitives.Multiply(wide, depth, wide);
            TensorPrimitives.Add(wide, start, wide);
            axis.Unwarp(wide[..^2]);
        });

    internal void Wrapped(Span<float> fractions) {
        if (Periodic) _ = fractions.Projected(1f, static (turn, share) => share - turn * float.Floor(share));
    }

    internal float Delta(float from, float to) => Periodic ? (float)double.Ieee754Remainder((double)to - from, Domain.Span) : to - from;
    internal float Constrained(float value) => Periodic ? Plain.Value(Euclid.Modulus(Plain.Fraction(value), 1f)) : float.Clamp(value, Domain.Low, Domain.High);

    internal (float Low, float High)[] Spans(Option<AxisRange> band)
        => band.Match(Some: range => {
            Span<float> ends = Fractions([range.From, range.To]);
            return Covered(ends[0], ends[1]);
        }, None: static () => [(0f, 1f)]);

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

    private protected virtual void Warp(Span<double> values) { }
    private protected virtual void Unwarp(Span<double> warped) { }

    private static Span<float> Shifted(Seq<(float From, float To)> stops, Span<float> shares)
        => stops.IsEmpty ? shares : shares.Projected(stops, static (held, share) => {
            int next = int.Clamp(~held.AsSpan().BinarySearch((share, float.PositiveInfinity)), 1, held.Count - 1);
            ((float low, float start), (float high, float end)) = (held[next - 1], held[next]);
            return (float)(start + ((double)share - low) / ((double)high - low) * ((double)end - start));
        });

    private Span<float> Converted(Span<float> values, Action<Axis, Span<double>> map) {
        if (Domain == AxisRange.Unit && this is Continuous { Mapping.IsNone: true, Scale.Curve: ScaleCurve.Linear or ScaleCurve.Periodic }) return values;
        int width = values.Length + 2;
        using SpanOwner<double> rented = width > Pocket ? SpanOwner<double>.Allocate(width) : SpanOwner<double>.Empty;
        Span<double> wide = width > Pocket ? rented.Span : stackalloc double[width];
        TensorPrimitives.ConvertTruncating(values, wide);
        (wide[^2], wide[^1]) = (Domain.From, Domain.To);
        map(this, wide);
        TensorPrimitives.ConvertTruncating(wide[..^2], values);
        return values;
    }

    // --- [TICKS]

    public Seq<Tick> Ticks(float least)
        => Stops.IsEmpty ? Marked(least) : Separated(toSeq(Plain.Marked(least).OrderBy(static tick => tick.Value)), least);

    internal Seq<(Tick Tick, float Share)> Projected(Seq<Tick> ticks) {
        float[] shares = [.. ticks.Map(static tick => tick.Value)];
        Fractions(shares);
        return ticks.Map((tick, index) => (tick, shares[index]));
    }

    internal Seq<(float Value, bool Major, float Share)> Placed(Option<Seq<Tick>> stated, float least)
        => Projected(toSeq(stated.IfNone(() => Ticks(least)).Filter(tick => Domain.Contains(tick.Value))
                .AggregateBy(static tick => Samples.Canonical(tick.Value), seed: false, static (major, tick) => major || tick.Major)
                .Select(static at => new Tick(at.Key, at.Value))).Strict())
            .Filter(static held => float.IsFinite(held.Share)).Map(static held => (held.Tick.Value, held.Tick.Major, held.Share)).Strict();

    internal Seq<Tick> Separated(Seq<Tick> ticks, float least) {
        float distance = (float)ScaleTicks.Share(least);
        float sign = float.CopySign(1f, Domain.Span);
        return Projected(ticks).Fold((Last: float.NegativeInfinity, Ticks: Seq<Tick>()), (state, row) => !row.Tick.Major ? (state.Last, state.Ticks.Add(row.Tick))
            : sign * row.Share - state.Last >= distance ? (sign * row.Share, state.Ticks.Add(row.Tick)) : state).Ticks;
    }

    internal bool Resolves(float pixels) => float.Abs(Domain.Span) >= pixels * Quantum;

    internal virtual float Snapped(float value, int steps, float least) {
        Seq<(float Value, bool Major, float Share)> ticks = Placed(None, least);
        float held = Constrained(value);
        if (ticks.IsEmpty) return held;
        float at = Fraction(held);
        int closest = TensorPrimitives.IndexOfMinMagnitude<float>([.. ticks.Map(tick => tick.Share - at)]);
        long target = closest + (long)steps * float.Sign(Domain.Span);
        return ticks[(int)long.Clamp(target, 0, ticks.Count - 1)].Value;
    }

    internal float Rounded(float value, int steps, Option<double> step, double origin = 0d)
        => step.Map(held => Constrained((float)(origin
            + (Math.Round((value - origin) / held, MidpointRounding.ToEven) + (double)steps * MathF.Sign(Domain.Span)) * held))).IfNone(value);

    private protected abstract Seq<Tick> Marked(float least);

    // --- [TEXT]

    public string Spoken(float value, QuantityFormat format) => Formatter(format)(value);

    public Fin<float> Parsed(AxisRange band, float current, string text, QuantityFormat format)
        => from read in Read(text, current, format)
           let parsed = (float)read
           from _ in Fault.Unless(Contains(band, parsed), SkiaReason.Range, parsed)
           select parsed;

    public abstract Func<float, string> Formatter(QuantityFormat format, Option<float> least = default);

    private protected virtual Fin<double> Read(string text, float current, QuantityFormat format) => format.Read(Notation.IfNone(static () => Scale.Free.Notation), current, text);
}
