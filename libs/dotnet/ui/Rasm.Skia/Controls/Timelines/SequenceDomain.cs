using System.Numerics;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SequenceDomain {
    public sealed record Continuous : SequenceDomain {
        public static Continuous Free { get; } = new();

        public double Step { get; init; }
        public double Origin { get; init; }
        public Option<AxisRange> Bounds { get; init; }
        public Option<Notation> Notation { get; init; }
        public Option<string> Unit { get; init; }
        public Option<string> Name { get; init; }

        internal Scale Scale
            => Notation.Map<Scale>(Scale.Of).IfNone(Scale.Free) switch {
                var scale when Step > 0d => scale with { Step = Step, Origin = Origin },
                var scale => scale,
            };
    }

    public sealed record Sampled : SequenceDomain {
        public long First { get; }
        public long Count { get; }
        public double Rate { get; }
        public bool Centered { get; }

        private Sampled(long first, long count, double rate, bool centered)
            => (First, Count, Rate, Centered) = (first, count, rate, centered);

        public long Last => First + (Count - 1L);
        public long Origin {
            get {
                float furthest = (float)double.MaxMagnitude(First, Last);
                float magnitude = float.Abs(furthest);
                return float.BitIncrement(magnitude) - magnitude > (Centered ? 0.5f : 1f) ? First : 0L;
            }
        }

        public NodaTime.Duration Length => TimeOf(Last);

        public SequenceCoordinates<NodaTime.Duration> Elapsed
            => new(at => NodaTime.Duration.Min(NodaTime.Duration.Max(at, NodaTime.Duration.Zero), Length), at => Coordinate(IndexAt(at)), at => TimeOf(IndexOf(at)));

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

        internal double Offset(long index) => (double)((Int128)index - Origin);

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

        private decimal Position(NodaTime.Duration elapsed)
            => elapsed <= NodaTime.Duration.Zero || Count is 1 ? 0m
                : elapsed.TotalSeconds * Rate > Count ? Count - 1L
                : decimal.Min(Count - 1L, (decimal)elapsed.ToInt128Nanoseconds() * (decimal)Rate / NodaConstants.NanosecondsPerSecond);
    }

    public sealed record Timed : SequenceDomain {
        public Instant Origin => Clock.Map(static clock => clock.Origin).IfNone(NodaConstants.UnixEpoch);
        public NodaTime.Duration Length { get; }
        public Option<NodaTime.Duration> Step { get; }
        public Option<(Instant Origin, DateTimeZone Zone)> Clock { get; }

        private Timed(NodaTime.Duration length, Option<NodaTime.Duration> step, Option<(Instant Origin, DateTimeZone Zone)> clock)
            => (Length, Step, Clock) = (length, step, clock);

        public SequenceCoordinates<NodaTime.Duration> Elapsed
            => new(at => NodaTime.Duration.Min(NodaTime.Duration.Max(at, NodaTime.Duration.Zero), Length), static at => (float)at.TotalSeconds,
                at => at switch {
                    > 0d when at < (float)Length.TotalSeconds => Step.Map(step => step * long.CreateSaturating(double.Round(at / step.TotalSeconds, Rounding)))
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

    public MidpointRounding Rounding { get; init; } = MidpointRounding.ToEven;

    public Option<AxisRange> Range => Grid.Extent.Bind(static ends => AxisRange.Validated((float)ends.From, (float)ends.To).ToOption());

    public Option<AxisRange> DisplayRange
        => this switch {
            Sampled sampled => AxisRange.Validated(sampled.Coordinate(sampled.First) - (sampled.Centered ? 0.5f : 0f),
                sampled.Centered ? sampled.Coordinate(sampled.Last) + 0.5f
                    : float.Max(sampled.Coordinate(sampled.First) + 1f, sampled.Coordinate(sampled.Last))).ToOption(),
            Continuous or Timed => Range,
        };

    public double MinimumSpan => Grid.Step;

    private (Option<(double From, double To)> Extent, double Origin, double Step) Grid
        => this switch {
            Continuous continuous => (continuous.Bounds.Map(static bounds => ((double)bounds.From, (double)bounds.To)), continuous.Origin,
                double.IsFinite(continuous.Origin) && continuous.Step is > 0d and < double.PositiveInfinity ? continuous.Step : 0d),
            Sampled sampled => (Some((sampled.Offset(sampled.First), sampled.Offset(sampled.Last))), sampled.Offset(sampled.First), 1d),
            Timed timed => (Some((0d, timed.Length.TotalSeconds)), 0d, timed.Step.Map(static step => step.TotalSeconds).IfNone(0d)),
        };

    // --- [AXES]

    public Fin<Axis> ToAxis(Option<AxisRange> display = default)
        => (display || DisplayRange).ToFin(Fault.Of(SkiaReason.Range, this)).Bind(shown => this switch {
            Continuous continuous => Axis.Continuous.Validated(shown, continuous.Scale).Map<Axis>(axis => axis with { Unit = continuous.Unit, Name = continuous.Name }),
            Sampled => new Axis.Continuous(shown, Scale.Count.Notation),
            Timed timed => timed.Clock.Match(
                Some: clock => Axis.Time.Validated(shown, clock.Origin, clock.Zone).Map<Axis>(static axis => axis),
                None: () => Axis.Continuous.Validated(shown, Scale.Of(new Notation.Time(timed.Step.IfNone(NodaTime.Duration.Epsilon))) with {
                    Step = timed.Step.Map(static step => step.TotalSeconds).IfNone(0d),
                }).Map<Axis>(static axis => axis)),
        });

    public Fin<PlotPlane.Track> Track(Option<PhysicalAxis> along = default, Option<AxisRange> display = default)
        => ToAxis(display).Map(axis => new PlotPlane.Track(along.IfNone(PhysicalAxis.Horizontal), axis));

    internal Guide Ruled(PhysicalAxis along, QuantityFormat format)
        => new(along) {
            Format = this is Sampled { Origin: not 0L } sampled ? Some<Func<float, string>>(at => format.Write(new Notation.Number(0), sampled.IndexOf(at))) : None,
        };

    // --- [EDITING]

    public float Quantize(double raw, AxisRange display, Option<AxisRange> bounds = default, bool snap = true)
        => At(double.IsNaN(raw) ? display.From : raw, EditingLimits(bounds), snap || this is Sampled ? Grid.Step : 0d);

    public float StepBy(float current, int steps, StepSize size, AxisRange display, Option<AxisRange> bounds = default, bool snap = true) {
        (double Low, double High) limits = EditingLimits(bounds);
        double quantum = snap ? Grid.Step * double.Min(size.Factor, 1d) : 0d;
        double stride = (Grid.Step > 0d ? Grid.Step : double.Abs((double)display.Span) * Scale.Percent.Step) * size.Factor;
        return (steps, float.IsFinite(current), this) switch {
            (0, true, _) => current,
            (_, false, _) => Quantize(current, display, bounds, snap),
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

    public Option<AxisRange> Window(float from, float to, AxisRange display, Option<AxisRange> bounds = default, bool snap = true)
        => AxisRange.Validated(Quantize(from, display, bounds, snap), Quantize(to, display, bounds, snap)).ToOption().Filter(Fits);

    public Option<float> At(MotionCycle cycle, NodaTime.Duration elapsed, AxisRange span)
        => cycle.At(elapsed).Map(progress => Quantize(double.Lerp(span.From, span.To, (float)progress), span, span));

    internal bool Fits(AxisRange range) {
        double width = (double)range.High - range.Low;
        double slack = double.Max((double)range.High - float.BitDecrement(range.High), (double)float.BitIncrement(range.Low) - range.Low);
        return width >= MinimumSpan || width + slack >= MinimumSpan;
    }

    internal (double Low, double High) EditingLimits(Option<AxisRange> bounds)
        => Grid.Extent.Map(static ends => (Low: double.Min(ends.From, ends.To), High: double.Max(ends.From, ends.To))).Match(
            Some: ends => bounds.Map(bound => (Low: double.Max(bound.Low, ends.Low), High: double.Min(bound.High, ends.High)))
                .Map(held => this is Sampled ? (Low: double.Ceiling(held.Low), High: double.Floor(held.High)) : held)
                .Filter(static held => held.Low <= held.High)
                .IfNone(ends),
            None: () => bounds.Map(static range => ((double)range.Low, (double)range.High)).IfNone((-float.MaxValue, float.MaxValue)));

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

    public T Seek(T current, float to) => Coordinate(current).Equals(to) ? _bounded(current) : ValueAt(to);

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
