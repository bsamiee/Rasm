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

    private Axis(AxisRange domain) => Domain = domain;

    public AxisRange Domain { get; private protected init; }
    public Option<int> Places { get; init; }
    public Option<string> Unit { get; init; }

    public int Decimals => Places.IfNone(() => Nice(Resolution * MathF.Abs(Domain.Span)).Map(static held => Digits(held.Step)).IfNone(0));

    public float Fraction(float value) => Extent switch { var (start, depth) => (Transformed(value) - start) / depth };

    public float Value(float fraction) => Extent switch { var (start, depth) => Inverted(start + (fraction * depth)) };

    public abstract Seq<Tick> Ticks(float least);

    public string Spoken(float value, CultureInfo culture) => string.Join(' ', Formatted(value, culture).Cons(Unit.ToSeq()));

    public virtual Option<Axis> WithDomain(AxisRange range) => Some(this with { Domain = range });

    public Option<Axis> Toward(Axis to, float progress) => Some(to with { Domain = Domain }).Filter(same => same == this).Bind(_ => Domain.Toward(to.Domain, progress)).Bind(WithDomain);

    public Fin<float> Parsed(AxisRange band, string text, CultureInfo culture)
        => float.TryParse(text, NumberStyles.Float, culture, out float parsed)
            ? Fault.Unless(Contains(band, parsed), UIReason.Range, parsed).Map(_ => parsed)
            : Fault.Of(UIReason.Unreadable, text);

    internal static int Digits(float step) => int.Max(0, (int)MathF.Ceiling(-MathF.Log10(step)));

    internal virtual float Bandwidth => 1f;

    internal void Fractions(Span<float> values) {
        (float start, float depth) = Extent;
        Transformed(values);
        TensorPrimitives.Subtract(values, start, values);
        TensorPrimitives.Divide(values, depth, values);
    }

    internal void Values(Span<float> fractions) {
        (float start, float depth) = Extent;
        TensorPrimitives.Multiply(fractions, depth, fractions);
        TensorPrimitives.Add(fractions, start, fractions);
        Inverted(fractions);
    }

    internal virtual float Wrapped(float fraction) => fraction;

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
        float[] apart = [.. ticks];
        Fractions(apart);
        TensorPrimitives.Subtract(apart, Fraction(value), apart);
        return Constrained(ticks.Length is 0 ? value : ticks[int.Clamp(TensorPrimitives.IndexOfMinMagnitude<float>(apart) + (steps * MathF.Sign(Domain.Span)), 0, ticks.Length - 1)]);
    }

    internal string Formatted(float value, CultureInfo culture) => Formatter(culture)(value);

    internal virtual Func<float, string> Formatter(CultureInfo culture) {
        string pattern = Pattern(Decimals);
        return value => value.ToString(pattern, culture);
    }

    internal bool Resolves(float pixels) {
        float largest = float.Max(MathF.Abs(Domain.From), MathF.Abs(Domain.To));
        return MathF.Abs(Domain.Span) >= pixels * (largest - MathF.BitDecrement(largest));
    }

    private protected (float Start, float Depth) Extent => Transformed(Domain.From) switch { var start => (start, Transformed(Domain.To) - start) };

    private protected virtual float Transformed(float value) => value;

    private protected virtual float Inverted(float transformed) => transformed;

    private protected virtual void Transformed(Span<float> values) { }

    private protected virtual void Inverted(Span<float> transformed) { }

    private protected float Rounded(float value, int steps, Option<float> step)
        => step.Map(held => Constrained((MathF.Round(value / held, MidpointRounding.ToEven) + (steps * MathF.Sign(Domain.Span))) * held)).IfNone(value);

    private protected static void Mirrored(Span<float> values, Action<Span<float>> shaped) {
        using SpanOwner<float> magnitudes = SpanOwner<float>.Allocate(values.Length);
        TensorPrimitives.Abs(values, magnitudes.Span);
        shaped(magnitudes.Span);
        TensorPrimitives.CopySign(magnitudes.Span, values, values);
    }

    private protected static string Pattern(int places) => $"#,0.{new string('#', places)};;0";

    private static Option<(float Step, int Divisions)> Nice(float span) {
        float decade = float.Exp10(MathF.Floor(MathF.Log10(span)));
        return Some<(float Step, int Divisions)>((span / decade) switch {
            <= 1f => (decade, 5),
            <= 2f => (2f * decade, 4),
            <= 5f => (5f * decade, 5),
            _ => (10f * decade, 5),
        }).Filter(static held => held.Step is > 0f and < float.PositiveInfinity);
    }

    public sealed record Linear(AxisRange Domain) : Axis(Domain) {
        public Factor Exponent { get; init; } = Factor.Unit;

        public override Seq<Tick> Ticks(float least)
            => (from nice in Nice(least * MathF.Abs(Domain.Span))
                let minor = nice.Step / (double)nice.Divisions
                let low = Math.Ceiling(Domain.Low / minor)
                let high = Math.Floor(Domain.High / minor)
                where Math.Abs(low) <= 1e15d && Math.Abs(high) <= 1e15d && high - low is >= 0d and <= 1e6d
                let first = (long)low
                select toSeq(Enumerable.Range(0, (int)(high - low) + 1).Select(offset => new Tick((float)((first + offset) * minor), (first + offset) % nice.Divisions is 0)).ToArray())).IfNone([]);

        internal override float Snapped(float value, int steps, float least) => Rounded(value, steps, Nice(least * MathF.Abs(Domain.Span)).Map(static held => held.Step));

        private protected override float Transformed(float value) => Raised(value, (float)Exponent);

        private protected override float Inverted(float transformed) => Raised(transformed, 1f / (float)Exponent);

        private protected override void Transformed(Span<float> values) => Raised(values, (float)Exponent);

        private protected override void Inverted(Span<float> transformed) => Raised(transformed, 1f / (float)Exponent);

        private static float Raised(float value, float exponent) => exponent is 1f ? value : MathF.CopySign(MathF.Pow(MathF.Abs(value), exponent), value);

        private static void Raised(Span<float> values, float exponent) => Mirrored(exponent is 1f ? [] : values, held => TensorPrimitives.Pow(held, exponent, held));
    }

    public sealed record SymLog(AxisRange Domain) : Axis(Domain) {
        public Factor Constant { get; init; } = Factor.Unit;

        public override Seq<Tick> Ticks(float least) {
            (float constant, float depth) = ((float)Constant, Extent.Depth);
            float decades = float.Max(1f, MathF.Ceiling(least * MathF.Abs(depth) / MathF.Log(10f)));
            float highest = MathF.Log10(float.Max(MathF.Abs(Domain.Low), MathF.Abs(Domain.High))) - MathF.Log10(constant);
            int powers = int.CreateSaturating(float.Max(0f, MathF.Floor(highest / decades) + 1f));
            float[] majors = [.. Enumerable.Range(-powers, (2 * powers) + 1)
                .Select(rank => rank is 0 ? 0f : MathF.CopySign(constant * float.Exp10(decades * (int.Abs(rank) - 1)), rank))
                .Where(Domain.Contains)];
            return majors.Length >= 3 ? toSeq(System.Array.ConvertAll(majors, static at => new Tick(at, Major: true))) : new Linear(Domain).Ticks(least);
        }

        private protected override float Transformed(float value) => MathF.CopySign(float.LogP1(MathF.Abs(value) / (float)Constant), value);

        private protected override float Inverted(float transformed) => MathF.CopySign(float.ExpM1(MathF.Abs(transformed)), transformed) * (float)Constant;

        private protected override void Transformed(Span<float> values)
            => Mirrored(values, held => {
                TensorPrimitives.Divide(held, (float)Constant, held);
                TensorPrimitives.LogP1(held, held);
            });

        private protected override void Inverted(Span<float> transformed)
            => Mirrored(transformed, held => {
                TensorPrimitives.ExpM1(held, held);
                TensorPrimitives.Multiply(held, (float)Constant, held);
            });
    }

    public sealed record Log : Axis {
        private const float Tolerance = 1e-4f;
        private const string Superscripts = "⁰¹²³⁴⁵⁶⁷⁸⁹⁻";

        private Log(AxisRange domain, float @base) : base(domain) => Base = @base;

        public float Base { get; }

        public static Fin<Log> Validated(AxisRange domain, float @base) => Fault.Unless(domain.Low > 0f && @base > 1f && float.IsFinite(@base), UIReason.Range, (domain, @base)).Map(_ => new Log(domain, @base));

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Base).Map(log => (Axis)(log with { Places = Places, Unit = Unit })).ToOption();

        public override Seq<Tick> Ticks(float least) {
            int first = (int)MathF.Ceiling(MathF.Log(Domain.Low, Base) - Tolerance);
            int last = (int)MathF.Floor(MathF.Log(Domain.High, Base) + Tolerance);
            float apart = least * MathF.Abs(Extent.Depth);
            int stride = int.Max(1, int.CreateSaturating(MathF.Ceiling(apart / MathF.Log(Base))));
            int multiples = stride is 1 && MathF.Log(Base / (Base - 1f)) >= apart ? int.CreateSaturating(MathF.Ceiling(Base)) - 1 : 1;
            return toSeq((from power in Enumerable.Range(first - 1, last - first + 2)
                          let decade = MathF.Pow(Base, power)
                          from multiple in Enumerable.Range(1, multiples)
                          let at = multiple * decade
                          where multiple is 1 ? power >= first && power % stride is 0 : Domain.Contains(at)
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
                    : value.ToString(Pattern(Places.IfNone(() => int.Max(0, 2 - (int)MathF.Floor(MathF.Log10(value))))), culture);
            };
        }

        private protected override float Transformed(float value) => MathF.Log(value);

        private protected override float Inverted(float transformed) => MathF.Exp(transformed);

        private protected override void Transformed(Span<float> values) => TensorPrimitives.Log(values, values);

        private protected override void Inverted(Span<float> transformed) => TensorPrimitives.Exp(transformed, transformed);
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
            return toSeq(Placed(major).Select(static at => new Tick(at, Major: true))
                .Concat(s_steps.TakeWhile(step => step != major).Last.ToSeq().Bind(step => toSeq(Placed(step))).Select(static at => new Tick(at, Major: false)))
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
            (float low, float high) = (float.Max(0f, MathF.Ceiling(Domain.Low / stride)), MathF.Floor(float.Min(Labels.Count - 1, Domain.High) / stride));
            return toSeq(Generate.LinearRange(low * stride, stride, high * stride)).Map(static index => new Tick((float)index, Major: true));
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

        private protected override float Transformed(float value) => Forward(value);

        private protected override float Inverted(float transformed) => Inverse(transformed);

        private protected override void Transformed(Span<float> values) => System.Array.ConvertAll(values.ToArray(), Forward.Invoke).CopyTo(values);

        private protected override void Inverted(Span<float> transformed) => System.Array.ConvertAll(transformed.ToArray(), Inverse.Invoke).CopyTo(transformed);
    }

    public sealed record Periodic(AxisRange Domain, int Grid, int Snap) : Axis(Domain) {
        private float Period => MathF.Abs(Domain.Span);

        public override Seq<Tick> Ticks(float least) {
            int divisions = Enumerable.Range(0, int.Max(0, Grid)).Select(step => Grid - step).FirstOrDefault(divisor => Grid % divisor is 0 && 1f / divisor >= least, 1);
            return toSeq(Range(0, divisions)).Map(index => new Tick(Domain.From + (index * Domain.Span / divisions), Major: true));
        }

        internal override float Wrapped(float fraction) => Euclid.Modulus(fraction, 1f);

        internal override void Wrapped(Span<float> fractions) {
            TensorPrimitives.Remainder(fractions, 1f, fractions);
            TensorPrimitives.Add(fractions, 1f, fractions);
            TensorPrimitives.Remainder(fractions, 1f, fractions);
        }

        internal override float Delta(float from, float to) => float.Ieee754Remainder(to - from, Period);

        internal override float Constrained(float value) => Value(Wrapped(Fraction(value)));

        internal override (float Low, float High)[] Spans(float from, float to) {
            (float start, float end) = (Fraction(from), Fraction(to));
            return (MathF.Abs(end - start), Wrapped(start), Wrapped(end)) switch {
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
