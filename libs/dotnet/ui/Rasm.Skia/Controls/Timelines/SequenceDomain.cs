using System.Numerics;
using NodaTime;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SequenceDomain {
    public sealed record Continuous(Scale Scale) : SequenceDomain;

    public sealed record Sampled : SequenceDomain {
        public long First { get; }
        public long Count { get; }
        public double Rate { get; }
        public bool Centered { get; }

        private Sampled(long first, long count, double rate, bool centered) {
            (First, Count, Rate, Centered) = (first, count, rate, centered);
            float furthest = float.Abs((float)double.MaxMagnitude(first, Last));
            Origin = float.BitIncrement(furthest) - furthest > (centered ? 0.5f : 1f) ? first : 0L;
            Length = TimeOf(Last);
        }

        public long Last => First + (Count - 1L);
        public long Origin { get; }

        public NodaTime.Duration Length { get; }

        public SequenceCoordinates<NodaTime.Duration> Elapsed
            => ElapsedWithin(Length, at => Coordinate(IndexAt(at)), at => TimeOf(IndexOf(at)));

        [MethodShape]
        public static Fin<Sampled> Validated(long count, long first = 0L, double rate = 1d, bool centered = false)
            => Fault.Unless(count > 0L && first <= long.MaxValue - (count - 1L) && rate is > 0d and < double.PositiveInfinity
                    && (count - 1L) / rate <= NodaTime.Duration.MaxValue.TotalSeconds, SkiaReason.Range, (count, first, rate))
                .Map(_ => new Sampled(first, count, rate, centered));

        public SequenceCoordinates<T> Indices<T>() where T : notnull, IBinaryInteger<T>
            => new(index => T.CreateSaturating(long.Clamp(long.CreateSaturating(index), First, Last)),
                index => Coordinate(long.CreateSaturating(index)), at => T.CreateSaturating(IndexOf(at)));

        public long IndexOf(double coordinate)
            => double.IsNaN(coordinate) ? First : First + long.Clamp(long.CreateSaturating(double.Round(coordinate - Offset(First), Rounding)), 0L, Count - 1L);

        public float Coordinate(long index) => (float)Offset(long.Clamp(index, First, Last));

        public long Advance(long index, long steps)
            => (long)Int128.Clamp((Int128)long.Clamp(index, First, Last) + steps, First, Last);

        public NodaTime.Duration TimeOf(long index)
            => Count is 1 || Rate >= (double)decimal.MaxValue ? NodaTime.Duration.Zero
                : NodaTime.Duration.FromNanoseconds(Int128.Min(NodaTime.Duration.MaxValue.ToInt128Nanoseconds(),
                    (Int128)decimal.Round((decimal)(long.Clamp(index, First, Last) - First) * NodaConstants.NanosecondsPerSecond / (decimal)Rate, MidpointRounding.ToEven)));

        public long IndexAt(NodaTime.Duration elapsed, Option<MidpointRounding> rounding = default)
            => First + (long)decimal.Round(Position(elapsed), 0, rounding.IfNone(Rounding));

        public (long Before, long After, double Progress) Bracket(NodaTime.Duration elapsed) {
            decimal position = Position(elapsed);
            long before = (long)decimal.Floor(position);
            return (First + before, First + (long)decimal.Ceiling(position), (double)(position - before));
        }

        internal double Offset(long index) => (double)((Int128)index - Origin);

        private decimal Position(NodaTime.Duration elapsed)
            => elapsed <= NodaTime.Duration.Zero ? 0m
                : elapsed >= Length ? Count - 1L
                : decimal.Min(Count - 1L, (decimal)elapsed.ToInt128Nanoseconds() * (decimal)Rate / NodaConstants.NanosecondsPerSecond);
    }

    public sealed record Timed : SequenceDomain {
        public NodaTime.Duration Length { get; }
        public Option<NodaTime.Duration> Step { get; }
        public Option<(Instant Origin, DateTimeZone Zone)> Clock { get; }

        private Timed(NodaTime.Duration length, Option<NodaTime.Duration> step, Option<(Instant Origin, DateTimeZone Zone)> clock)
            => (Length, Step, Clock) = (length, step, clock);

        public Instant Origin => Clock.Map(static clock => clock.Origin).IfNone(NodaConstants.UnixEpoch);

        public SequenceCoordinates<NodaTime.Duration> Elapsed
            => ElapsedWithin(Length, static at => (float)at.TotalSeconds,
                at => at switch {
                    > 0d when at < (float)Length.TotalSeconds => Step.Map(step => step.ToInt128Nanoseconds() * Int128.CreateSaturating(double.Round(at / step.TotalSeconds, Rounding)))
                        .Filter(nanos => nanos <= Length.ToInt128Nanoseconds()).Map(NodaTime.Duration.FromNanoseconds)
                        .Filter(stepped => ((float)stepped.TotalSeconds).Equals((float)at))
                        .IfNone(() => NodaTime.Duration.FromSeconds(double.Min(at, Length.TotalSeconds))),
                    > 0d => Length,
                    _ => NodaTime.Duration.Zero,
                });

        public SequenceCoordinates<Instant> Instants => Elapsed.Over(elapsed => Origin + elapsed, at => at - Origin);

        [MethodShape]
        public static Fin<Timed> Validated(NodaTime.Duration length, Option<NodaTime.Duration> step = default, Option<(Instant Origin, DateTimeZone Zone)> clock = default)
            => from valid in Fault.Unless(length > NodaTime.Duration.Zero && step.ForAll(static quantum => quantum > NodaTime.Duration.Zero), SkiaReason.Range, (length, step))
               let domain = new Timed(length, step, clock)
               from _ in domain.ToAxis()
               select domain;

        public static Fin<Timed> AtRate(NodaTime.Duration length, double rate, Option<(Instant Origin, DateTimeZone Zone)> clock = default)
            => (1d / rate) is >= (1d / NodaConstants.NanosecondsPerSecond) and var seconds && seconds < NodaTime.Duration.MaxValue.TotalSeconds
                ? Validated(length, NodaTime.Duration.FromSeconds(seconds), clock)
                : Fault.Of(SkiaReason.Range, rate);
    }

    private static readonly Domain<long>.Measured s_frames = new(Scale.Count);

    public MidpointRounding Rounding { get; init; } = MidpointRounding.ToEven;

    private static SequenceCoordinates<NodaTime.Duration> ElapsedWithin(NodaTime.Duration length, Func<NodaTime.Duration, float> coordinate, Func<double, NodaTime.Duration> value)
        => new(at => NodaTime.Duration.Min(NodaTime.Duration.Max(at, NodaTime.Duration.Zero), length), coordinate, value);

    public Option<AxisRange> Range {
        get {
            (double low, double high) = Grid.Extent;
            return AxisRange.Validated((float)low, (float)high).ToOption();
        }
    }

    public Option<AxisRange> DisplayRange
        => this switch {
            Sampled { Centered: true } sampled => AxisRange.Validated(sampled.Coordinate(sampled.First) - 0.5f, sampled.Coordinate(sampled.Last) + 0.5f).ToOption(),
            Sampled { Count: 1 } sampled => AxisRange.Validated(sampled.Coordinate(sampled.First), sampled.Coordinate(sampled.First) + 1f).ToOption(),
            Sampled or Continuous or Timed => Range,
        };

    public double MinimumSpan => Grid.Step;

    private ((double Low, double High) Extent, double Origin, double Step) Grid
        => this switch {
            Continuous { Scale: var scale } => (scale.Limits, scale.Origin, double.IsFinite(scale.Origin) && scale.Step is > 0d and < double.PositiveInfinity ? scale.Step : 0d),
            Sampled sampled => ((sampled.Offset(sampled.First), sampled.Offset(sampled.Last)), sampled.Offset(sampled.First), 1d),
            Timed timed => ((0d, timed.Length.TotalSeconds), 0d, timed.Step.Map(static step => step.TotalSeconds).IfNone(0d)),
        };

    public static implicit operator SequenceDomain(Scale scale) => new Continuous(scale);

    // --- [AXES]

    public Fin<Axis> ToAxis(Option<AxisRange> display = default)
        => (display || DisplayRange).ToFin(Fault.Of(SkiaReason.Range, this)).Bind(shown => this switch {
            Continuous { Scale: var scale } => Axis.Continuous.Validated(shown, scale).Map<Axis>(static axis => axis),
            Sampled => new Axis.Continuous(shown, s_frames.Scale),
            Timed timed => timed.Clock.Match(
                Some: clock => Axis.Time.Validated(shown, clock.Origin, clock.Zone).Map<Axis>(static axis => axis),
                None: () => Axis.Continuous.Validated(shown, Scale.Of(new Notation.Time(timed.Step.IfNone(NodaTime.Duration.Epsilon))) with {
                    Step = MinimumSpan,
                }).Map<Axis>(static axis => axis)),
        });

    public Fin<PlotPlane.Track> Track(Option<PhysicalAxis> along = default, Option<AxisRange> display = default)
        => ToAxis(display).Map(axis => new PlotPlane.Track(along.IfNone(PhysicalAxis.Horizontal), axis));

    internal AxisGuide Ruled(PhysicalAxis along, QuantityFormat format)
        => new(along) {
            Format = this is Sampled { Origin: not 0L } sampled ? Some<Func<float, string>>(at => s_frames.Written(format, sampled.IndexOf(at))) : None,
        };

    // --- [EDITING]

    public float Quantize(double raw, AxisRange display, Option<AxisRange> bounds = default, bool snap = true)
        => Quantize(raw, display, EditingLimits(bounds), snap);

    internal float Quantize(double raw, AxisRange display, (double Low, double High) limits, bool snap)
        => At(double.IsNaN(raw) ? display.From : raw, limits, snap || this is Sampled ? MinimumSpan : 0d);

    public float StepBy(float current, int steps, StepSize size, AxisRange display, Option<AxisRange> bounds = default, bool snap = true) {
        (double Low, double High) limits = EditingLimits(bounds);
        double step = MinimumSpan;
        double quantum = snap ? step * double.Min(size.Factor, 1d) : 0d;
        double stride = (step > 0d ? step : double.Abs((double)display.Span) * Scale.Percent.Step) * size.Factor;
        return (steps, float.IsFinite(current), this) switch {
            (0, true, _) => current,
            (_, false, _) => Quantize(current, display, limits, snap),
            (_, true, Sampled sampled) => At(sampled.Coordinate(sampled.Advance(sampled.IndexOf(current),
                long.CreateSaturating(steps * double.Max(1d, size.Factor)))), limits, 1d),
            (_, true, Continuous or Timed) => At(double.FusedMultiplyAdd(steps, stride, Rounded(current, quantum)), limits, quantum),
        };
    }

    public float EndOf(float current, int sign, AxisRange display, Option<AxisRange> bounds = default) {
        (double low, double high) = EditingLimits(bounds || Some(display));
        float end = At(sign > 0 ? display.High : display.Low, (low, high), Grid.Step);
        return (sign > 0 ? current < end : current > end) ? end : At(sign > 0 ? high : low, (low, high), 0d);
    }

    public Option<AxisRange> Window(float from, float to, AxisRange display, Option<AxisRange> bounds = default, bool snap = true) {
        (double Low, double High) limits = EditingLimits(bounds);
        return AxisRange.Validated(Quantize(from, display, limits, snap), Quantize(to, display, limits, snap)).ToOption().Filter(Fits);
    }

    public Option<float> At(MotionCycle cycle, NodaTime.Duration elapsed, AxisRange span)
        => cycle.At(elapsed).Map(progress => Quantize(double.Lerp(span.From, span.To, (float)progress), span, span));

    internal float Adjusted(float current, Adjustment change, AxisRange display, Option<AxisRange> bounds)
        => change switch {
            Adjustment.Step step => StepBy(current, step.Count, step.StepSize, display, bounds, step.StepSize != StepSize.Fine),
            Adjustment.End end => EndOf(current, end.Sign, display, bounds),
            double number => Quantize(number, display, bounds),
        };

    internal bool Fits(AxisRange range) {
        double width = (double)range.High - range.Low;
        double slack = double.Max((double)range.High - float.BitDecrement(range.High), (double)float.BitIncrement(range.Low) - range.Low);
        return width + slack >= MinimumSpan;
    }

    internal (double Low, double High) EditingLimits(Option<AxisRange> bounds) {
        (double from, double to) = Grid.Extent;
        double low = double.Min(float.MaxValue, double.MaxNumber(-float.MaxValue, double.Min(from, to)));
        double high = double.Max(-float.MaxValue, double.MinNumber(float.MaxValue, double.Max(from, to)));
        return bounds.Map(bound => (Low: double.Max(bound.Low, low), High: double.Min(bound.High, high)))
            .Map(held => this is Sampled ? (Low: double.Ceiling(held.Low), High: double.Floor(held.High)) : held)
            .Filter(static held => held.Low <= held.High).IfNone((low, high));
    }

    private float At(double raw, (double Low, double High) bounds, double step)
        => Samples.Canonical((float)double.Clamp(Rounded(double.Clamp(raw, bounds.Low, bounds.High), step), bounds.Low, bounds.High));

    private double Rounded(double value, double step) {
        double origin = Grid.Origin;
        double index = (value - origin) / step;
        return step > 0d && double.IsFinite(index) ? double.FusedMultiplyAdd(double.Round(index, Rounding), step, origin) : value;
    }
}

public sealed record SequenceCoordinates<T> where T : notnull {
    private readonly Func<T, T> _bounded;
    private readonly Func<T, float> _coordinate;
    private readonly Func<double, T> _value;

    internal SequenceCoordinates(Func<T, T> bounded, Func<T, float> coordinate, Func<double, T> value)
        => (_bounded, _coordinate, _value) = (bounded, coordinate, value);

    public float Coordinate(T value) => _coordinate(_bounded(value));
    public T ValueAt(double coordinate) => _bounded(_value(coordinate));
    public T Seek(T current, float to) {
        T bounded = _bounded(current);
        return _coordinate(bounded).Equals(to) ? bounded : ValueAt(to);
    }
    public Cue.Point PointAt(T value, Option<StyleRole> role = default) => new(Coordinate(value)) { Role = role.IfNone(StyleRole.Needle) };

    public Option<Cue.Clip> ClipBetween(T start, T end)
        => AxisRange.Validated(Coordinate(start), Coordinate(end)).ToOption().Map(static span => new Cue.Clip(span));

    public Bound<float> Playhead(Bound<T> value) => value.Focused(current => Some(Coordinate(current)), (current, to) => Seek(current, to));

    public Bound<AxisRange> Window(Bound<(T Start, T End)> ends)
        => ends.Focused(held => ClipBetween(held.Start, held.End).Map(static clip => clip.Span),
            (held, span) => (Seek(held.Start, span.From), Seek(held.End, span.To)));

    public Lens<TItem, Cue> Points<TItem>(Lens<TItem, T> value, Option<Func<TItem, StyleRole>> role = default)
        => Lens<TItem, Cue>.New(item => PointAt(value.Get(item), role.Map(read => read(item))), cue => item => cue switch {
            Cue.Point point => value.Set(Seek(value.Get(item), point.At), item),
            Cue.Clip => item,
        });

    public Lens<TItem, Cue> Clips<TItem>(Lens<TItem, (T Start, T End)> ends)
        => Lens<TItem, Cue>.New(
            item => {
                (T start, T end) = ends.Get(item);
                return ClipBetween(start, end).Map<Cue>(static clip => clip).IfNone(() => PointAt(start));
            },
            cue => item => {
                (T start, T end) = ends.Get(item);
                (float from, float to) = cue switch {
                    Cue.Clip clip => (clip.Span.From, clip.Span.To),
                    Cue.Point point => (point.At, point.At),
                };
                return ends.Set((Seek(start, from), Seek(end, to)), item);
            });

    public SequenceCoordinates<TOther> Over<TOther>(Func<T, TOther> to, Func<TOther, T> from) where TOther : notnull
        => new(value => to(_bounded(from(value))), value => _coordinate(from(value)), at => to(_value(at)));
}
