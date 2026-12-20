using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using NodaTime;
using NodaTime.Text;
using NodaTime.TimeZones;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Mounting;

namespace Rasm.Presentation.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<PresentationReason>>]
public sealed partial class AxisRange : IInterpolated<AxisRange> {
    public static AxisRange Unit { get; } = new(0f, 1f);

    public float From { get; }
    public float To { get; }

    internal static Seq<Lens<AxisRange, float>> Ends { get; } = [
        Lens<AxisRange, float>.New(static range => range.From, static from => range => Validated(from, range.To).IfFail(range)),
        Lens<AxisRange, float>.New(static range => range.To, static to => range => Validated(range.From, to).IfFail(range)),
    ];

    public float Span => To - From;
    public float Mid => (float)(((double)From + To) / 2d);
    public float Low => float.Min(From, To);
    public float High => float.Max(From, To);

    public bool Contains(float value) => value >= Low && value <= High;

    public static Option<AxisRange> Around(float low, float high)
        => (low.CompareTo(high), low, MathF.Max(MathF.Abs(low) / 2f, float.Epsilon)) switch {
            (not 0, _, _) => Validated(low, high).ToOption(),
            (_, 0f, _) => Validated(-0.5f, 0.5f).ToOption(),
            (_, _, var half) => Validated(MathF.Max(-float.MaxValue, low - half), MathF.Min(float.MaxValue, low + half)).ToOption(),
        };

    public Option<AxisRange> Scaled(float from, float to, float factor)
        => Factor.Validated(factor).ToOption()
            .Bind(scale => Validated((float)(to + ((double)From - from) * (float)scale), (float)(to + ((double)To - from) * (float)scale)).ToOption());

    public Option<AxisRange> Shifted(float delta) => Validated(From + delta, To + delta).ToOption();

    [MethodShape]
    public static Fin<AxisRange> Validated(float from, float to) => TryCreate(from, to, out AxisRange? made, out Fault<PresentationReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<PresentationReason>? validationError, ref float from, ref float to) {
        (from, to) = (Samples.Canonical(from), Samples.Canonical(to));
        validationError = float.IsFinite(from) && float.IsFinite(to) && float.IsFinite(to - from)
            && from.CompareTo(to) is not 0
            ? null : Fault.Of(PresentationReason.Range, (from, to));
    }

    public Option<AxisRange> Toward(AxisRange to, float progress) => Validated(float.Lerp(From, to.From, progress), float.Lerp(To, to.To, progress)).ToOption();

    public float Distance(AxisRange to) => float.Hypot(to.From - From, to.To - To);
}

public closed record Axis : IInterpolated<Axis> {
    private const float Resolution = 0.01f;
    private const float Tolerance = 1e-4f;
    private const float Beyond = 1e3f;
    private const double Densest = 1e6d;
    internal const int Pocket = 16;

    private static readonly Seq<(int Mantissa, int Shift, int Divisions)> s_decade = [(1, 0, 5), (2, 0, 4), (5, 0, 5), (1, 1, 5)];

    private Axis(AxisRange domain, Option<Notation> notation = default) => (Domain, Notation) = (domain, notation);

    public AxisRange Domain { get; private protected init; }
    public Option<Notation> Notation { get; init; }
    public Option<string> Unit { get; init; }
    public Option<string> Name { get; init; }

    public int Decimals => (Places || Nice(Resolution * MathF.Abs(Domain.Span)).Map(static held => held.Places)).IfNone(0);

    public bool Compatible(Axis other)
        => Unit.Match(
               Some: left => other.Unit.Exists(right => string.Equals(left, right, StringComparison.OrdinalIgnoreCase)),
               None: () => other.Unit.IsNone)
           && this switch {
               Linear => other is Linear,
               SymLog => other is SymLog,
               Log => other is Log,
               Time => other is Time,
               Band band => other is Band otherBand && band.Labels == otherBand.Labels,
               Aligned aligned => other is Aligned otherAligned ? aligned.Basis.Compatible(otherAligned.Basis) : aligned.Basis.Compatible(other),
               Warped => other is Warped,
               Periodic => other is Periodic,
           };

    public float Fraction(float value) => Fractions([value])[0];

    public float Value(float fraction) => Values([fraction])[0];

    public abstract Seq<(float Value, bool Major)> Ticks(float least);

    public string Spoken(float value, QuantityFormat format) => Formatter(format)(value);

    public static Func<Reach, Fin<Axis>> Over(Scale scale) => reach => Curved(scale, reach).Map(axis => axis with { Notation = scale.Notation });

    public virtual Option<Axis> WithDomain(AxisRange range) => Some(this with { Domain = range });

    public virtual Option<Axis> Toward(Axis to, float progress) => Some(to with { Domain = Domain }).Filter(same => same == this).Bind(_ => Domain.Toward(to.Domain, progress)).Bind(WithDomain);

    public virtual float Distance(Axis to) => Domain.Distance(to.Domain);

    public Fin<float> Parsed(AxisRange band, float current, string text, QuantityFormat format)
        => from read in format.Read(Notation.IfNone(() => new Notation.Number(Decimals)), current, text)
           let parsed = (float)read
           from _ in Fault.Unless(Contains(band, parsed), PresentationReason.Range, parsed)
           select parsed;

    internal virtual float Bandwidth => 1f;

    internal virtual Option<Band> Bands => this is Band band ? Some(band) : None;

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

    internal virtual bool Ordered => true;

    internal virtual void Wrapped(Span<float> fractions) { }

    internal virtual float Delta(float from, float to) => to - from;

    internal virtual float Constrained(float value) => float.Clamp(value, Domain.Low, Domain.High);

    internal virtual bool Contains(AxisRange band, float value) => band.Contains(value);

    internal (float Low, float High)[] Spans(float from, float to) {
        Span<float> ends = Fractions([from, to]);
        return Covered(ends[0], ends[1]);
    }

    internal virtual (float Low, float High)[] Covered(float start, float end) => Between(start, end);

    internal static (float Low, float High)[] Between(float start, float end) => float.IsNaN(start) || float.IsNaN(end) ? [] : [(Bounded(float.Min(start, end)), Bounded(float.Max(start, end)))];

    internal static float Bounded(float fraction)
        => fraction switch {
            float.PositiveInfinity => Beyond,
            float.NegativeInfinity => -Beyond,
            _ => fraction,
        };

    internal static Option<(double Step, int Divisions, int Places)> Nice(float least)
        => Some(Math.Floor(Math.Log10(least))).Filter(double.IsFinite).Map(static held => (int)held)
            .Bind(decade => s_decade.Map(row => (Step: row.Mantissa * Math.Pow(10d, int.Max(0, decade + row.Shift)) / Math.Pow(10d,
                int.Max(0, -decade - row.Shift)), row.Divisions, Places: int.Max(0, -decade - row.Shift)))
               .Find(held => (float)held.Step >= least && (float)held.Step is > 0f and < float.PositiveInfinity));

    internal virtual float Snapped(float value, int steps, float least) {
        float[] ticks = [.. Ticks(least).Map(static tick => tick.Value)];
        Span<float> apart = Fractions([.. ticks]);
        TensorPrimitives.Subtract(apart, Fraction(value), apart);
        return Constrained(ticks.Length is 0 ? value : ticks[int.Clamp(TensorPrimitives.IndexOfMinMagnitude<float>(apart) + steps * MathF.Sign(Domain.Span), 0, ticks.Length - 1)]);
    }

    internal virtual Func<float, string> Formatter(QuantityFormat format) {
        string pattern = Pattern(Decimals);
        return Notation.Match<Func<float, string>>(
            Some: quantity => value => format.Write(quantity, Samples.Canonical(value)),
            None: () => value => Samples.Canonical(value).ToString(pattern, format.Culture));
    }

    private Option<int> Places
        => Notation.Bind(static quantity => quantity switch {
            Notation.Number { Decimals: var places } => Some(places),
            Notation.Spatial { } or Notation.Angle { } or Notation.Time { } or Notation.Physical { } => Option<int>.None,
        });

    private static Fin<Axis> Curved(Scale scale, Reach reach)
        => scale.Curve switch {
            ScaleCurve.Linear => new Linear(Spanned(scale, reach)),
            ScaleCurve.Power { Exponent: var exponent } => Factor.Validated((float)exponent).Map(power => (Axis)new Linear(Spanned(scale, reach)) { Exponent = power }),
            ScaleCurve.Log { Base: var radix } => Log.Validated(Stated(scale)
                .IfNone(() => reach.Positive.Bind(range => Powers(range, (float)radix)).IfNone(new AxisRange(1f, (float)radix))), (float)radix)
                .Map(static log => (Axis)log),
            ScaleCurve.SymmetricLog { Threshold: var threshold } => Factor.Validated((float)threshold)
                .Map(constant => (Axis)new SymLog(Spanned(scale, reach)) { Constant = constant }),
            ScaleCurve.Periodic { Period: var period } => from domain in AxisRange.Validated((float)scale.Origin, (float)(scale.Origin + period))
                                                          let divisions = scale.Step switch {
                                                              > 0d and var step => int.CreateSaturating(double.Round(period / step, MidpointRounding.ToEven)),
                                                              _ => 0,
                                                          }
                                                          select (Axis)new Periodic(domain, divisions, divisions),
        };

    private static AxisRange Spanned(Scale scale, Reach reach) => Stated(scale).IfNone(() => reach.Rounded);

    private static Option<AxisRange> Stated(Scale scale) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        return AxisRange.Validated((float)low, (float)high).ToOption();
    }

    private static Option<AxisRange> Powers(AxisRange range, float @base) {
        double low = Math.Floor(Math.Log(range.Low, @base) + Tolerance);
        double high = Math.Ceiling(Math.Log(range.High, @base) - Tolerance);
        return AxisRange.Validated((float)Math.Max(float.Epsilon, Math.Pow(@base, low)), (float)Math.Min(float.MaxValue, Math.Pow(@base, Math.Max(low + 1d, high)))).ToOption();
    }

    private protected float Quantum {
        get {
            float largest = float.Abs(float.MaxMagnitude(Domain.From, Domain.To));
            return largest - float.BitDecrement(largest);
        }
    }

    internal bool Resolves(float pixels) => float.Abs(Domain.Span) >= pixels * Quantum;

    private protected double Depth {
        get {
            Span<double> ends = [Domain.From, Domain.To];
            Transformed(ends, stackalloc double[2]);
            return Math.Abs(ends[1] - ends[0]);
        }
    }

    private protected virtual void Transformed(Span<double> values, Span<double> room) { }

    private protected virtual void Restored(Span<double> values, Span<double> room) { }

    private protected float Rounded(float value, int steps, Option<double> step)
        => step.Map(held => Constrained((float)((Math.Round(value / held, MidpointRounding.ToEven) + (double)steps * MathF.Sign(Domain.Span)) * held))).IfNone(value);

    private protected static string Pattern(int places) => $"#,0.{new string('#', places)};;0";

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

    public sealed record Linear(AxisRange Domain) : Axis(Domain) {
        public Factor Exponent { get; init; } = Factor.Unit;

        private Option<(double Step, int Divisions, int Places)> Interval(float least) => Nice(float.Max(least * float.Abs(Domain.Span), Quantum));

        public override Seq<(float Value, bool Major)> Ticks(float least)
            => (from nice in Interval(least)
                let divisions = nice.Step / nice.Divisions >= Quantum ? nice.Divisions : 1
                let minor = nice.Step / divisions
                let first = Math.Ceiling(double.Max(float.MinValue, float.BitDecrement(Domain.Low)) / minor)
                let count = Math.Floor(double.Min(float.MaxValue, float.BitIncrement(Domain.High)) / minor) - first
                where Math.Abs(first) <= 1e15d && count is >= 0d and <= Densest
                select toSeq(Enumerable.Range(0, (int)count + 1)
                    .Select(offset => (Value: Samples.Canonical((float)((first + offset) * minor)), Major: (first + offset) % divisions is 0d))
                    .Where(tick => Domain.Contains(tick.Value)).DistinctBy(static tick => tick.Value).ToArray())).IfNone([]);

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Interval(least).Map(static held => held.Step));

        private protected override void Transformed(Span<double> values, Span<double> room) => Raised(values, room, (float)Exponent);

        private protected override void Restored(Span<double> values, Span<double> room) => Raised(values, room, 1d / (float)Exponent);

        private static void Raised(Span<double> values, Span<double> room, double power) {
            Span<double> bent = values[..(power is 1d ? 0 : values.Length)];
            Span<double> magnitudes = room[..bent.Length];
            TensorPrimitives.Abs(bent, magnitudes);
            TensorPrimitives.Pow(magnitudes, power, magnitudes);
            TensorPrimitives.CopySign(magnitudes, bent, bent);
        }
    }

    public sealed record SymLog(AxisRange Domain) : Axis(Domain) {
        public Factor Constant { get; init; } = Factor.Unit;

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            double constant = (float)Constant;
            double decades = Math.Max(1d, Math.Ceiling(least * Depth / Constants.Ln10));
            int powers = int.CreateSaturating(Math.Max(0d, Math.Floor(Math.Log10(Math.Abs(float.MaxMagnitude(Domain.From, Domain.To)) / constant) / decades) + 2d));
            float[] majors = [.. Enumerable.Range(-powers, 2 * powers + 1)
                .Select(rank => rank is 0 ? 0f : (float)Math.CopySign(constant * Math.Pow(10d, decades * (int.Abs(rank) - 1)), rank))
                .Where(Domain.Contains)];
            return majors.Length >= 3 ? toSeq(System.Array.ConvertAll(majors, static at => (Value: at, Major: true))) : new Linear(Domain).Ticks(least);
        }

        private protected override void Transformed(Span<double> values, Span<double> room)
            => values.Projected((float)Constant, static (constant, value) => double.CopySign(SpecialFunctions.Log1p(double.Abs(value) / constant), value));

        private protected override void Restored(Span<double> values, Span<double> room)
            => values.Projected((float)Constant, static (constant, warped) => double.CopySign(constant * SpecialFunctions.Expm1(double.Abs(warped)), warped));
    }

    public sealed record Log : Axis {
        private Log(AxisRange domain, float @base, float reference) : base(domain) => (Base, Reference) = (@base, reference);

        public float Base { get; }
        public float Reference { get; }

        [MethodShape]
        public static Fin<Log> Validated(AxisRange domain, float @base) => Validated(domain, @base, 1f);

        public static Fin<Log> Validated(AxisRange domain, float @base, float reference)
            => Fault.Unless(domain.Low > 0f && @base > 1f && float.IsFinite(@base) && reference > 0f && float.IsFinite(reference),
                PresentationReason.Range, (domain, @base, reference)).Map(_ => new Log(domain, @base, reference));

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Base, Reference).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            (double radix, double apart) = (Math.Log(Base), least * Depth);
            int stride = int.CreateSaturating(Math.Max(1d, Math.Ceiling(apart / radix)));
            int multiples = stride is 1 && Reference.Equals(1f) && Math.Log(Base / (Base - 1d)) >= apart ? int.CreateSaturating(MathF.Ceiling(Base)) - 1 : 1;
            int first = int.CreateSaturating(Math.Ceiling((Math.Log(Domain.Low / Reference) / radix - Tolerance) / stride));
            int last = int.CreateSaturating(Math.Floor((Math.Log(Domain.High / Reference) / radix + Tolerance) / stride));
            return toSeq((from rank in Enumerable.Range(first - 1, last - first + 2)
                          let decade = Reference * Math.Pow(Base, (double)rank * stride)
                          from multiple in Enumerable.Range(1, multiples)
                          let at = Samples.Canonical((float)(multiple * decade))
                          where multiple is 1 ? rank >= first : Domain.Contains(at)
                          select (Value: at, Major: multiple is 1)).ToArray());
        }

        internal override Func<float, string> Formatter(QuantityFormat format) {
            Func<float, string> plain = base.Formatter(format);
            if (Notation.IsSome)
                return plain;

            string radix = Base.ToString(format.Culture);
            return value => (value, Power: MathF.Log(value / Reference, Base)) switch {
                ( > 0f and < float.PositiveInfinity, var power) when MathF.Abs(power - MathF.Round(power, MidpointRounding.ToEven)) <= Tolerance && !Reference.Equals(1f)
                    => ((int)MathF.Round(power, MidpointRounding.ToEven)).ToString("+0;-0;0", format.Culture),
                ( > 0f and < float.PositiveInfinity, var power) when MathF.Abs(power - MathF.Round(power, MidpointRounding.ToEven)) <= Tolerance
                    => string.Concat(radix, string.Concat(
                        from digit in ((int)MathF.Round(power, MidpointRounding.ToEven)).ToString(CultureInfo.InvariantCulture)
                        select digit switch {
                            '-' => '⁻',
                            _ => "⁰¹²³⁴⁵⁶⁷⁸⁹"[digit - '0'],
                        })),
                ( > 0f and < float.PositiveInfinity, _) =>
                    Samples.Canonical(value).ToString(Pattern(Places.IfNone(() => int.Max(0, 2 - int.CreateSaturating(MathF.Floor(MathF.Log10(value)))))), format.Culture),
                _ => plain(value),
            };
        }

        private protected override void Transformed(Span<double> values, Span<double> room) {
            TensorPrimitives.Max(values, 0d, values);
            TensorPrimitives.Log(values, values);
        }

        private protected override void Restored(Span<double> values, Span<double> room) => TensorPrimitives.Exp(values, values);
    }

    public sealed record Time : Axis {
        private const double Margin = 2d * 366d * 86_400d;

        private static readonly LocalDateTime s_epoch = new LocalDate(0, 1, 1).AtMidnight();

        private static readonly Seq<(PeriodUnits Unit, int Count)> s_steps =
            from row in Seq<(PeriodUnits Unit, Seq<int> Counts)>(
                (PeriodUnits.Seconds, [1, 5, 15, 30]), (PeriodUnits.Minutes, [1, 5, 15, 30]), (PeriodUnits.Hours, [1, 3, 6, 12]),
                (PeriodUnits.Days, [1, 2]), (PeriodUnits.Weeks, [1]), (PeriodUnits.Months, [1, 3, 6]))
            from count in row.Counts
            select (row.Unit, count);

        private Time(AxisRange domain, Instant origin, DateTimeZone zone) : base(domain) => (Origin, Zone) = (origin, zone);

        public Instant Origin { get; }
        public DateTimeZone Zone { get; }
        public IsoDayOfWeek WeekStart { get; init; } = IsoDayOfWeek.Monday;

        [MethodShape]
        public static Fin<Time> Validated(AxisRange domain, Instant origin, DateTimeZone zone)
            => Fault.Unless(domain.Low - Margin >= (Instant.MinValue - origin).TotalSeconds && domain.High
                + Margin <= (Instant.MaxValue - origin).TotalSeconds, PresentationReason.Range, (domain, origin))
                .Map(_ => new Time(domain, origin, zone));

        public static Func<Reach, Fin<Axis>> Over(Instant origin, DateTimeZone zone) => reach => Validated(reach.Range.IfNone(AxisRange.Unit), origin, zone).Map(static time => (Axis)time);

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Origin, Zone).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            (PeriodUnits Unit, int Count) major = Chosen(least);
            return toSeq(s_steps.TakeWhile(step => step != major).Last.ToSeq().Prepend(major)
                .SelectMany((step, rank) => Placed(step).Map(at => (Value: at, Major: rank is 0)))
                .DistinctBy(static tick => tick.Value)
                .OrderBy(static tick => tick.Value)
                .ToArray());
        }

        internal override Func<float, string> Formatter(QuantityFormat format) {
            LocalDateTimePattern pattern = LocalDateTimePattern.Create(Chosen(Resolution).Unit switch {
                PeriodUnits.Seconds => format.Culture.DateTimeFormat.LongTimePattern,
                PeriodUnits.Minutes or PeriodUnits.Hours => format.Culture.DateTimeFormat.ShortTimePattern,
                PeriodUnits.Days or PeriodUnits.Weeks => format.Culture.DateTimeFormat.MonthDayPattern,
                PeriodUnits.Months => format.Culture.DateTimeFormat.YearMonthPattern,
                _ => "uuuu",
            }, format.Culture);
            return value => pattern.Format(Local(Constrained(value)));
        }

        private (PeriodUnits Unit, int Count) Chosen(float least) {
            LocalDateTime low = Local(Domain.Low);
            Instant start = Placing(low);
            double need = least * MathF.Abs(Domain.Span);
            double Length(PeriodUnits units, int count)
                => units switch {
                    PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => Stride(units, count).ToDuration().TotalSeconds,
                    _ => (Placing(low.Plus(Stride(units, count))) - start).TotalSeconds,
                };
            return s_steps.Find(step => Length(step.Unit, step.Count) >= need)
                .IfNone(() => (PeriodUnits.Years, (int)Math.Ceiling(Nice((float)(need / Length(PeriodUnits.Years, 1))).Map(static held => held.Step).IfNone(1d))));
        }

        private Seq<float> Placed((PeriodUnits Unit, int Count) step) {
            LocalDateTime epoch = step.Unit is PeriodUnits.Weeks ? s_epoch.With(DateAdjusters.PreviousOrSame(WeekStart)) : s_epoch;
            (Instant start, Instant end) = (Moment(Domain.Low), Moment(Domain.High));
            Offset[] offsets = [.. Zone.GetZoneIntervals(start, end + NodaTime.Duration.Epsilon).Select(static interval => interval.WallOffset)];
            long Elapsed(Instant at, Offset offset) => Period.Between(epoch, at.WithOffset(offset).LocalDateTime, step.Unit).ToBuilder()[step.Unit];
            (long low, long high) = (Elapsed(start, offsets.Min()), Elapsed(end, offsets.Max()));
            long first = low + Euclid.Modulus(-low, step.Count);
            long last = (high - first) / step.Count;
            return toSeq(Enumerable.Range(0, high >= first && last < Densest ? (int)last + 1 : 0)
                .Select(rank => epoch.Plus(Stride(step.Unit, first + (long)rank * step.Count)))
                .Select(Zone.MapLocal)
                .SelectMany<ZoneLocalMapping, ZonedDateTime>(static mapping => mapping.Count switch {
                    2 => [mapping.First(), mapping.Last()],
                    _ => [mapping.LocalDateTime.InZoneLeniently(mapping.Zone)],
                })
                .Select(at => (float)(at.ToInstant() - Origin).TotalSeconds)
                .Where(Domain.Contains)
                .ToArray());
        }

        private Instant Placing(LocalDateTime local) => local.InZoneLeniently(Zone).ToInstant();

        private Instant Moment(float seconds) => Origin + NodaTime.Duration.FromSeconds(seconds);

        private LocalDateTime Local(float seconds) => Moment(seconds).InZone(Zone).LocalDateTime;

        private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();
    }

    public sealed record Band : Axis {
        private Band(AxisRange domain, Seq<string> labels, Fraction padding) : base(domain) => (Labels, Padding) = (labels, padding);

        public Seq<string> Labels { get; }
        public Fraction Padding { get; }

        [MethodShape]
        public static Fin<Band> Validated(Seq<string> labels, Fraction padding) => AxisRange.Validated(-0.5f, labels.Count - 0.5f).Map(domain => new Band(domain, labels, padding));

        public static Func<Reach, Fin<Axis>> Over(Seq<string> labels, Fraction padding) => _ => Validated(labels, padding).Map(static band => (Axis)band);

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            int stride = int.CreateSaturating(float.Max(1f, MathF.Ceiling(least * MathF.Abs(Domain.Span))));
            return toSeq(Generate.LinearRange(float.Max(0f, MathF.Ceiling(Domain.Low / stride) * stride), stride,
                float.Min(Labels.Count - 1, Domain.High))).Map(static index => (Value: (float)index, Major: true));
        }

        public float Edge(float value, int steps) => float.Clamp(MathF.Round(value + 0.5f, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span), 0f, Labels.Count) - 0.5f;

        internal override float Bandwidth => (float)Padding.Complement;

        internal override float Snapped(float value, int steps, float least) => Constrained(Indexed(MathF.Round(value, MidpointRounding.ToEven) + steps * MathF.Sign(Domain.Span)));

        internal override Func<float, string> Formatter(QuantityFormat format) => value => Labels[Indexed(MathF.Round(value, MidpointRounding.ToEven))];

        private int Indexed(float value) => int.Clamp(int.CreateSaturating(value), 0, Labels.Count - 1);
    }

    public sealed record Aligned : Axis {
        private readonly LinearSpline _forward;
        private readonly LinearSpline _inverse;

        private Aligned(Axis basis, Seq<(float Value, float Share)> stops, LinearSpline forward, LinearSpline inverse) : base(basis.Domain, basis.Notation)
            => (Basis, Stops, _forward, _inverse) = (basis, stops, forward, inverse);

        public Axis Basis { get; }
        public Seq<(float Value, float Share)> Stops { get; }

        [MethodShape]
        public static Fin<Aligned> Validated(Axis basis, Seq<(float Value, float Share)> stops) {
            Seq<(float Value, float Share)> knots = toSeq(stops.OrderBy(static stop => stop.Share)).Strict();
            float[] positions = [.. knots.Map(static stop => stop.Value)];
            basis.Fractions(positions);
            return from valid in Fault.Unless(knots.Count >= 2 && knots.ForAll(static stop => stop.Share is >= 0f and <= 1f)
                && TensorPrimitives.IsFiniteAll(positions), PresentationReason.Range, stops)
                   from ordered in Fault.Unless(Enumerable.Range(1, knots.Count - 1).All(index =>
                       knots[index - 1].Share < knots[index].Share && positions[index - 1] < positions[index]), PresentationReason.Order, stops)
                   let inputs = System.Array.ConvertAll(positions, static value => (double)value)
                   let outputs = (double[])[.. knots.Map(static stop => (double)stop.Share)]
                   select new Aligned(basis, knots, LinearSpline.InterpolateSorted(inputs, outputs), LinearSpline.InterpolateSorted(outputs, inputs));
        }

        public bool Equals([NotNullWhen(true)] Aligned? other) => other is not null && base.Equals(other) && Basis == other.Basis && Stops == other.Stops;

        public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Basis, Stops);

        public override Option<Axis> Toward(Axis to, float progress)
            => to is Aligned other && Stops.Count == other.Stops.Count && Notation == other.Notation
                ? Basis.Toward(other.Basis, progress).Bind(axis => Validated(axis, Stops.Zip(other.Stops, (from, end) =>
                    (float.Lerp(from.Value, end.Value, progress), float.Lerp(from.Share, end.Share, progress)))).ToOption()).Map(axis => (Axis)(axis with { Notation = Notation }))
                : None;

        public override float Distance(Axis to)
            => to is Aligned other && Stops.Count == other.Stops.Count
                ? Stops.Zip(other.Stops, static (a, b) => float.Hypot(b.Value - a.Value, b.Share - a.Share)).Fold(Basis.Distance(other.Basis), float.Hypot)
                : float.PositiveInfinity;

        public override Option<Axis> WithDomain(AxisRange range)
            => Basis.WithDomain(range).Bind(axis => Validated(axis, Stops.Map(stop => (axis.Value(Basis.Fraction(stop.Value)), stop.Share))).ToOption())
                .Map(axis => (Axis)(axis with { Notation = Notation }));

        public override Seq<(float Value, bool Major)> Ticks(float least) => Basis.Ticks(least);

        internal override Span<float> Fractions(Span<float> values) => Basis.Fractions(values).Projected(_forward, static (curve, value) => (float)curve.Interpolate(value));

        internal override Span<float> Values(Span<float> fractions) => Basis.Values(fractions.Projected(_inverse, static (curve, share) => (float)curve.Interpolate(share)));

        internal override Func<float, string> Formatter(QuantityFormat format) => (Basis with { Notation = Notation }).Formatter(format);
        internal override float Bandwidth => Basis.Bandwidth;
        internal override Option<Band> Bands => Basis.Bands;
        internal override bool Ordered => Basis.Ordered;
        internal override void Wrapped(Span<float> fractions) => Basis.Wrapped(fractions);
        internal override float Delta(float from, float to) => Basis.Delta(from, to);
        internal override float Constrained(float value) => Basis.Constrained(value);
        internal override bool Contains(AxisRange band, float value) => Basis.Contains(band, value);
        internal override (float Low, float High)[] Covered(float start, float end) => Basis.Covered(start, end);
        internal override float Snapped(float value, int steps, float least) => Basis.Snapped(value, steps, least);
    }

    public sealed record Warped(AxisRange Domain, Func<float, float> Forward, Func<float, float> Inverse) : Axis(Domain) {
        public override Seq<(float Value, bool Major)> Ticks(float least)
            => least > 0f ? toSeq(Range(0, int.CreateSaturating(MathF.Floor(1f / least) + 1f)))
                .Map(index => Snapped(Value(index * least), 0, least)).Distinct().Map(static at => (Value: at, Major: true)) : [];

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Nice(MathF.Abs(Value(Fraction(value) + least) - value)).Map(static held => held.Step));

        private protected override void Transformed(Span<double> values, Span<double> room) => Applied(values, Forward);

        private protected override void Restored(Span<double> values, Span<double> room) => Applied(values, Inverse);

        private static void Applied(Span<double> values, Func<float, float> map) => values.Projected(map, static (project, value) => (double)project((float)value));
    }

    public sealed record Periodic(AxisRange Domain, int Grid, int Snap) : Axis(Domain) {
        private float Period => MathF.Abs(Domain.Span);

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            int divisions = Enumerable.Range(0, int.Max(0, Grid)).Select(step => Grid - step).FirstOrDefault(divisor => Grid % divisor is 0 && 1f / divisor >= least, 1);
            return toSeq(Range(0, divisions)).Map(index => (Value: Samples.Canonical(float.Lerp(Domain.From, Domain.To, index / (float)divisions)), Major: true));
        }

        internal override void Wrapped(Span<float> fractions) {
            using SpanOwner<float> rented = SpanOwner<float>.Allocate(fractions.Length > Pocket ? fractions.Length : 0);
            Span<float> whole = fractions.Length > Pocket ? rented.Span : stackalloc float[Pocket];
            Span<float> floors = whole[..fractions.Length];
            TensorPrimitives.Floor(fractions, floors);
            TensorPrimitives.Subtract(fractions, floors, fractions);
        }

        internal override float Delta(float from, float to) => float.Ieee754Remainder(to - from, Period);

        internal override float Constrained(float value) => Value(Euclid.Modulus(Fraction(value), 1f));

        internal override bool Ordered => false;

        internal override (float Low, float High)[] Covered(float start, float end)
            => (MathF.Abs(end - start), Euclid.Modulus(start, 1f), Euclid.Modulus(end, 1f)) switch {
                (float.NaN, _, _) => [],
                ( >= 1f, _, _) => [(0f, 1f)],
                (_, var low, var high) when high > low => [(low, high)],
                (var apart, var low, var high) when low.CompareTo(high) is 0 => [apart > 0.5f ? (0f, 1f) : (low, low)],
                (_, var low, > 0f and var high) => [(low, 1f), (0f, high)],
                (_, var low, _) => [(low, 1f)],
            };

        internal override float Snapped(float value, int steps, float least) {
            float step = Domain.Span / Snap;
            return Snap > 0 ? Constrained(Domain.From + (MathF.Round((value - Domain.From) / step, MidpointRounding.ToEven) + steps) * step) : value;
        }

        internal override bool Contains(AxisRange band, float value) => band.Contains(band.Low + Euclid.Modulus(value - band.Low, Period));
    }
}
