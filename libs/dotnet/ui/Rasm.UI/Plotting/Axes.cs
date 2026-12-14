using System.Collections.Generic;
using System.Globalization;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using NodaTime;
using NodaTime.Text;
using Rasm.UI.Motion;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal)]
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

    public Option<AxisRange> Scaled(float from, float to, float factor)
        => Factor.Validated(factor).ToOption().Bind(scale => Validated((float)(to + (((double)From - from) * (float)scale)), (float)(to + (((double)To - from) * (float)scale))).ToOption());

    public Option<AxisRange> Shifted(float delta) => Validated(From + delta, To + delta).ToOption();

    public static Fin<AxisRange> Validated(float from, float to)
        => Fault.Unless(float.IsFinite(from) && float.IsFinite(to) && float.IsFinite(to - from) && from.CompareTo(to) is not 0, UIReason.Range, (from, to)).Map(_ => new AxisRange(from, to));

    public Option<AxisRange> Toward(AxisRange to, float progress) => Validated(float.Lerp(From, to.From, progress), float.Lerp(To, to.To, progress)).ToOption();
}

public readonly record struct Tick(float Value, bool Major);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Axis : IInterpolated<Axis> {
    private const float Resolution = 0.01f;

    private static readonly Seq<(float Factor, int Divisions)> s_decade = [(1f, 5), (2f, 4), (5f, 5), (10f, 5)];

    private Axis(AxisRange domain) => Domain = domain;

    public AxisRange Domain { get; private protected init; }
    public Option<int> Places { get; init; }
    public Option<string> Unit { get; init; }

    public int Decimals => Places.IfNone(() => Nice(Resolution * MathF.Abs(Domain.Span)).Map(static held => Digits(held.Step)).IfNone(0));

    public float Fraction(float value) => Fractions([value])[0];

    public float Value(float fraction) => Values([fraction])[0];

    public abstract Seq<Tick> Ticks(float least);

    public string Spoken(float value, CultureInfo culture) => string.Join(' ', Formatted(value, culture).Cons(Unit.ToSeq()));

    public virtual Option<Axis> WithDomain(AxisRange range) => Some(this with { Domain = range });

    public Option<Axis> Toward(Axis to, float progress) => Some(to with { Domain = Domain }).Filter(same => same == this).Bind(_ => Domain.Toward(to.Domain, progress)).Bind(WithDomain);

    public Fin<float> Parsed(AxisRange band, string text, CultureInfo culture)
        => float.TryParse(text, NumberStyles.Float, culture, out float parsed)
            ? Fault.Unless(Contains(band, parsed), UIReason.Range, parsed).Map(_ => parsed)
            : Fault.Of(UIReason.Unreadable, text);

    internal static int Digits(float step) => int.Max(0, int.CreateSaturating(MathF.Ceiling(-MathF.Log10(step))));

    internal virtual float Bandwidth => 1f;

    internal Span<float> Fractions(Span<float> values)
        => Widened(values, static (axis, wide) => {
            (double start, double depth) = axis.Extent;
            axis.Transform.Forward(wide);
            TensorPrimitives.Subtract(wide, start, wide);
            TensorPrimitives.Divide(wide, depth, wide);
        });

    internal Span<float> Values(Span<float> fractions)
        => Widened(fractions, static (axis, wide) => {
            (double start, double depth) = axis.Extent;
            TensorPrimitives.Multiply(wide, depth, wide);
            TensorPrimitives.Add(wide, start, wide);
            axis.Transform.Inverse(wide);
        });

    internal virtual void Wrapped(Span<float> fractions) { }

    internal virtual float Delta(float from, float to) => to - from;

    internal virtual float Constrained(float value) => float.Clamp(value, Domain.Low, Domain.High);

    internal virtual bool Contains(AxisRange band, float value) => band.Contains(value);

    internal virtual (float Low, float High)[] Spans(float from, float to) {
        (float start, float end) = (Fraction(from), Fraction(to));
        return [(float.Min(start, end), float.Max(start, end))];
    }

    internal virtual float Snapped(float value, int steps, float least) {
        float[] ticks = [.. Ticks(least).Map(static tick => tick.Value)];
        Span<float> apart = Fractions([.. ticks]);
        TensorPrimitives.Subtract(apart, Fraction(value), apart);
        return Constrained(ticks.Length is 0 ? value : ticks[int.Clamp(TensorPrimitives.IndexOfMinMagnitude<float>(apart) + (steps * MathF.Sign(Domain.Span)), 0, ticks.Length - 1)]);
    }

    internal string Formatted(float value, CultureInfo culture) => Formatter(culture)(value);

    internal virtual Func<float, string> Formatter(CultureInfo culture) => Pattern(Decimals) switch { var pattern => value => value.ToString(pattern, culture) };

    internal bool Resolves(float pixels) {
        float largest = MathF.Abs(float.MaxMagnitude(Domain.From, Domain.To));
        return MathF.Abs(Domain.Span) >= pixels * (largest - MathF.BitDecrement(largest));
    }

    private protected (double Start, double Depth) Extent {
        get {
            Span<double> ends = [Domain.From, Domain.To];
            Transform.Forward(ends);
            return (ends[0], ends[1] - ends[0]);
        }
    }

    private protected virtual (Action<Span<double>> Forward, Action<Span<double>> Inverse) Transform => (static _ => { }, static _ => { });

    private protected float Rounded(float value, int steps, Option<float> step)
        => step.Map(held => Constrained((MathF.Round(value / held, MidpointRounding.ToEven) + (steps * MathF.Sign(Domain.Span))) * held)).IfNone(value);

    private protected static void Mirrored(Span<double> values, Action<Span<double>> shaped) {
        using SpanOwner<double> magnitudes = SpanOwner<double>.Allocate(values.Length);
        TensorPrimitives.Abs(values, magnitudes.Span);
        shaped(magnitudes.Span);
        TensorPrimitives.CopySign(magnitudes.Span, values, values);
    }

    private protected static string Pattern(int places) => $"#,0.{new string('#', places)};;0";

    private static Option<(float Step, int Divisions)> Nice(float span)
        => float.Exp10(MathF.Floor(MathF.Log10(span))) switch {
            var decade => s_decade.Map(held => (Step: held.Factor * decade, held.Divisions)).Find(held => held.Step >= span && held.Step is > 0f and < float.PositiveInfinity),
        };

    private Span<float> Widened(Span<float> values, Action<Axis, Span<double>> map) {
        using SpanOwner<double> wide = SpanOwner<double>.Allocate(values.Length);
        TensorPrimitives.ConvertTruncating<float, double>(values, wide.Span);
        map(this, wide.Span);
        TensorPrimitives.ConvertTruncating<double, float>(wide.Span, values);
        return values;
    }

    public sealed record Linear(AxisRange Domain) : Axis(Domain) {
        public Factor Exponent { get; init; } = Factor.Unit;

        public override Seq<Tick> Ticks(float least)
            => (from nice in Nice(least * MathF.Abs(Domain.Span))
                let minor = nice.Step / (double)nice.Divisions
                let first = Math.Ceiling(Domain.Low / minor)
                let count = Math.Floor(Domain.High / minor) - first
                where Math.Abs(first) <= 1e15d && count is >= 0d and <= 1e6d
                select toSeq(Enumerable.Range(0, (int)count + 1).Select(offset => new Tick((float)((first + offset) * minor), (first + offset) % nice.Divisions is 0d)).ToArray())).IfNone([]);

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Nice(least * MathF.Abs(Domain.Span)).Map(static held => held.Step));

        private protected override (Action<Span<double>> Forward, Action<Span<double>> Inverse) Transform
            => Exponent == Factor.Unit ? base.Transform : (
                values => Mirrored(values, held => TensorPrimitives.Pow(held, (float)Exponent, held)),
                values => Mirrored(values, held => TensorPrimitives.Pow(held, 1d / (float)Exponent, held)));
    }

    public sealed record SymLog(AxisRange Domain) : Axis(Domain) {
        public Factor Constant { get; init; } = Factor.Unit;

        public override Seq<Tick> Ticks(float least) {
            float constant = (float)Constant;
            float decades = (float)Math.Max(1d, Math.Ceiling(least * Math.Abs(Extent.Depth) / Constants.Ln10));
            float highest = MathF.Log10(MathF.Abs(float.MaxMagnitude(Domain.From, Domain.To))) - MathF.Log10(constant);
            int powers = int.CreateSaturating(float.Max(0f, MathF.Floor(highest / decades) + 1f));
            float[] majors = [.. Enumerable.Range(-powers, (2 * powers) + 1)
                .Select(rank => rank is 0 ? 0f : MathF.CopySign(constant * float.Exp10(decades * (int.Abs(rank) - 1)), rank))
                .Where(Domain.Contains)];
            return majors.Length >= 3 ? toSeq(System.Array.ConvertAll(majors, static at => new Tick(at, Major: true))) : new Linear(Domain).Ticks(least);
        }

        private protected override (Action<Span<double>> Forward, Action<Span<double>> Inverse) Transform => (
            values => {
                TensorPrimitives.Divide(values, (float)Constant, values);
                Mirrored(values, static held => TensorPrimitives.LogP1(held, held));
            },
            values => {
                Mirrored(values, static held => TensorPrimitives.ExpM1(held, held));
                TensorPrimitives.Multiply(values, (float)Constant, values);
            }
        );
    }

    public sealed record Log : Axis {
        private const float Tolerance = 1e-4f;
        private const string Superscripts = "⁰¹²³⁴⁵⁶⁷⁸⁹⁻";

        private Log(AxisRange domain, float @base) : base(domain) => Base = @base;

        public float Base { get; }

        public static Fin<Log> Validated(AxisRange domain, float @base) => Fault.Unless(domain.Low > 0f && @base > 1f && float.IsFinite(@base), UIReason.Range, (domain, @base)).Map(_ => new Log(domain, @base));

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Base).Map(log => (Axis)(log with { Places = Places, Unit = Unit })).ToOption();

        public override Seq<Tick> Ticks(float least) {
            (double radix, double apart) = (Math.Log(Base), least * Math.Abs(Extent.Depth));
            int stride = int.CreateSaturating(Math.Max(1d, Math.Ceiling(apart / radix)));
            int multiples = stride is 1 && Math.Log(Base / (Base - 1d)) >= apart ? int.CreateSaturating(MathF.Ceiling(Base)) - 1 : 1;
            int first = int.CreateSaturating(Math.Ceiling(((Math.Log(Domain.Low) / radix) - Tolerance) / stride));
            int last = int.CreateSaturating(Math.Floor(((Math.Log(Domain.High) / radix) + Tolerance) / stride));
            return toSeq((from rank in Enumerable.Range(first - 1, last - first + 2)
                          let decade = MathF.Pow(Base, (float)rank * stride)
                          from multiple in Enumerable.Range(1, multiples)
                          let at = multiple * decade
                          where multiple is 1 ? rank >= first : Domain.Contains(at)
                          select new Tick(at, Major: multiple is 1)).ToArray());
        }

        internal override Func<float, string> Formatter(CultureInfo culture) {
            Func<float, string> plain = base.Formatter(culture);
            string radix = Base.ToString(culture);
            return value => {
                float power = MathF.Log(value, Base);
                float whole = MathF.Round(power, MidpointRounding.ToEven);
                return value is not (> 0f and < float.PositiveInfinity) ? plain(value)
                    : MathF.Abs(power - whole) <= Tolerance
                    ? string.Concat(radix, string.Concat(((int)whole).ToString(CultureInfo.InvariantCulture).Select(static digit => Superscripts["0123456789-".IndexOf(digit, StringComparison.Ordinal)])))
                    : value.ToString(Pattern(Places.IfNone(() => int.Max(0, 2 - int.CreateSaturating(MathF.Floor(MathF.Log10(value)))))), culture);
            };
        }

        private protected override (Action<Span<double>> Forward, Action<Span<double>> Inverse) Transform
            => (static values => TensorPrimitives.Log(values, values), static values => TensorPrimitives.Exp(values, values));
    }

    public sealed record Time(AxisRange Domain, Instant Origin, DateTimeZone Zone) : Axis(Domain) {
        private static readonly LocalDateTime s_epoch = new LocalDate(0, 1, 1).AtMidnight();

        private static readonly Seq<(PeriodUnits Unit, int Count)> s_steps =
            from row in Seq<(PeriodUnits Unit, Seq<int> Counts)>(
                (PeriodUnits.Seconds, [1, 5, 15, 30]), (PeriodUnits.Minutes, [1, 5, 15, 30]), (PeriodUnits.Hours, [1, 3, 6, 12]),
                (PeriodUnits.Days, [1, 2]), (PeriodUnits.Weeks, [1]), (PeriodUnits.Months, [1, 3, 6]))
            from count in row.Counts
            select (row.Unit, count);

        public IsoDayOfWeek WeekStart { get; init; } = IsoDayOfWeek.Monday;

        public override Seq<Tick> Ticks(float least) {
            (PeriodUnits Unit, int Count) major = Chosen(least);
            return toSeq(s_steps.TakeWhile(step => step != major).Last.ToSeq().Prepend(major)
                .SelectMany((step, rank) => Placed(step).Select(at => new Tick(at, Major: rank is 0)))
                .DistinctBy(static tick => tick.Value)
                .OrderBy(static tick => tick.Value)
                .ToArray());
        }

        internal override Func<float, string> Formatter(CultureInfo culture) {
            LocalDateTimePattern pattern = LocalDateTimePattern.Create(Chosen(Resolution).Unit switch {
                PeriodUnits.Seconds => culture.DateTimeFormat.LongTimePattern,
                PeriodUnits.Minutes or PeriodUnits.Hours => culture.DateTimeFormat.ShortTimePattern,
                PeriodUnits.Days or PeriodUnits.Weeks => culture.DateTimeFormat.MonthDayPattern,
                PeriodUnits.Months => culture.DateTimeFormat.YearMonthPattern,
                _ => "uuuu",
            }, culture);
            return value => pattern.Format(Local(value));
        }

        private (PeriodUnits Unit, int Count) Chosen(float least) {
            LocalDateTime low = Local(Domain.Low);
            Instant start = Placing(low);
            double need = least * MathF.Abs(Domain.Span);
            double Length(PeriodUnits units, int count) => (Placing(low.Plus(Stride(units, count))) - start).TotalSeconds;
            return s_steps.Find(step => Length(step.Unit, step.Count) >= need)
                .IfNone(() => (PeriodUnits.Years, (int)MathF.Ceiling(Nice((float)(need / Length(PeriodUnits.Years, 1))).Map(static held => held.Step).IfNone(1f))));
        }

        private IEnumerable<float> Placed((PeriodUnits Unit, int Count) step) {
            LocalDateTime epoch = step.Unit is PeriodUnits.Weeks ? s_epoch.With(DateAdjusters.PreviousOrSame(WeekStart)) : s_epoch;
            long elapsed = Period.Between(epoch, Local(Domain.Low), step.Unit).ToBuilder()[step.Unit];
            return SuperEnumerable.Generate(elapsed - Euclid.Modulus(elapsed, step.Count), count => count + step.Count)
                .Select(count => (float)(Placing(epoch.Plus(Stride(step.Unit, count))) - Origin).TotalSeconds)
                .SkipWhile(at => at < Domain.Low)
                .TakeWhile(at => at <= Domain.High);
        }

        private Instant Placing(LocalDateTime local) => local.InZoneLeniently(Zone).ToInstant();

        private LocalDateTime Local(float seconds) => (Origin + NodaTime.Duration.FromSeconds(seconds)).InZone(Zone).LocalDateTime;

        private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();
    }

    public sealed record Band : Axis {
        private Band(AxisRange domain, Seq<string> labels, Fraction padding) : base(domain) => (Labels, Padding) = (labels, padding);

        public Seq<string> Labels { get; }
        public Fraction Padding { get; }

        public static Fin<Band> Validated(Seq<string> labels, Fraction padding) => AxisRange.Validated(-0.5f, labels.Count - 0.5f).Map(domain => new Band(domain, labels, padding));

        public override Seq<Tick> Ticks(float least) {
            int stride = int.CreateSaturating(float.Max(1f, MathF.Ceiling(least * MathF.Abs(Domain.Span))));
            return toSeq(Generate.LinearRange(float.Max(0f, MathF.Ceiling(Domain.Low / stride) * stride), stride, float.Min(Labels.Count - 1, Domain.High))).Map(static index => new Tick((float)index, Major: true));
        }

        public float Edge(float value, int steps) => float.Clamp(MathF.Round(value + 0.5f, MidpointRounding.ToEven) + (steps * MathF.Sign(Domain.Span)), 0f, Labels.Count) - 0.5f;

        internal override float Bandwidth => (float)Padding.Complement;

        internal override float Snapped(float value, int steps, float least) => Constrained(Indexed(MathF.Round(value, MidpointRounding.ToEven) + (steps * MathF.Sign(Domain.Span))));

        internal override Func<float, string> Formatter(CultureInfo culture) => value => Labels[Indexed(MathF.Round(value, MidpointRounding.ToEven))];

        private int Indexed(float value) => int.Clamp(int.CreateSaturating(value), 0, Labels.Count - 1);
    }

    public sealed record Scale(AxisRange Domain, Func<float, float> Forward, Func<float, float> Inverse) : Axis(Domain) {
        public override Seq<Tick> Ticks(float least)
            => least > 0f ? toSeq(Range(0, int.CreateSaturating(MathF.Floor(1f / least) + 1f))).Map(index => Snapped(Value(index * least), 0, least)).Distinct().Map(static at => new Tick(at, Major: true)) : [];

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Nice(MathF.Abs(Value(Fraction(value) + least) - value)).Map(static held => held.Step));

        private protected override (Action<Span<double>> Forward, Action<Span<double>> Inverse) Transform => (
            values => values.ToArray().Select(at => (double)Forward((float)at)).CopyTo(values),
            values => values.ToArray().Select(at => (double)Inverse((float)at)).CopyTo(values));
    }

    public sealed record Periodic(AxisRange Domain, int Grid, int Snap) : Axis(Domain) {
        private float Period => MathF.Abs(Domain.Span);

        public override Seq<Tick> Ticks(float least) {
            int divisions = Enumerable.Range(0, int.Max(0, Grid)).Select(step => Grid - step).FirstOrDefault(divisor => Grid % divisor is 0 && 1f / divisor >= least, 1);
            return toSeq(Range(0, divisions)).Map(index => new Tick(Domain.From + (index * Domain.Span / divisions), Major: true));
        }

        internal override void Wrapped(Span<float> fractions) {
            using SpanOwner<float> whole = SpanOwner<float>.Allocate(fractions.Length);
            TensorPrimitives.Floor(fractions, whole.Span);
            TensorPrimitives.Subtract(fractions, whole.Span, fractions);
        }

        internal override float Delta(float from, float to) => float.Ieee754Remainder(to - from, Period);

        internal override float Constrained(float value) => Value(Euclid.Modulus(Fraction(value), 1f));

        internal override (float Low, float High)[] Spans(float from, float to) {
            (float start, float end) = (Fraction(from), Fraction(to));
            return (MathF.Abs(end - start), Euclid.Modulus(start, 1f), Euclid.Modulus(end, 1f)) switch {
                ( >= 1f, _, _) => [(0f, 1f)],
                (_, var low, var high) when high > low => [(low, high)],
                (_, var low, > 0f and var high) => [(low, 1f), (0f, high)],
                (_, var low, _) => [(low, 1f)],
            };
        }

        internal override float Snapped(float value, int steps, float least)
            => Snap > 0 ? (Domain.Span / Snap) switch { var step => Constrained(Domain.From + ((MathF.Round((value - Domain.From) / step, MidpointRounding.ToEven) + steps) * step)) } : value;

        internal override bool Contains(AxisRange band, float value) => band.Contains(band.Low + Euclid.Modulus(value - band.Low, Period));
    }
}
