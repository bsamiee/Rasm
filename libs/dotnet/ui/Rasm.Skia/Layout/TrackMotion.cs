using Rasm.Editing;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TrackSample(Key Target, TrackPartition Value, NodaTime.Duration Elapsed, Seq<double> Velocities, bool Settled) {
    public Option<double> PointExtent { get; init; }
}

public sealed record TrackMotion {
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();
    private readonly Seq<TimingCurve> _curves;
    private Option<(double From, double To)> Extents { get; init; }

    public Key Target { get; }
    public TrackPartition From { get; }
    public TrackPartition Value { get; }
    public NodaTime.Duration Start { get; }
    public TimingCurve Curve { get; }
    public Seq<Key> Keys { get; }

    private TrackMotion(Key target, TrackPartition from, TrackPartition to, Seq<TimingCurve> curves, NodaTime.Duration start, TimingCurve curve, Seq<Key> keys)
        => (Target, From, Value, _curves, Start, Curve, Keys) = (target, from, to, curves, start, curve, keys);

    public static TrackMotion Settled(Key target, TrackPartition partition, NodaTime.Duration now, Seq<Key> keys = default)
        => new(target, partition, partition, [], now, s_instant, keys.Strict());

    public static TrackMotion Between(Key target, TrackPartition from, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => curve.Animates && from.Count == to.Count && from != to
            ? new(target, from, to, [], now, curve, keys.Strict())
            : Settled(target, to, now, keys);

    public static TrackMotion Between(Key target, Seq<float> from, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default) {
        TrackPartition start = TrackPartition.FromWidths(from);
        TrackPartition end = TrackPartition.FromWidths(to);
        double before = Sum(from);
        double after = Sum(to);
        return curve.Animates && start.Count == end.Count && (start != end || before.CompareTo(after) is not 0)
            ? new TrackMotion(target, start, end, [], now, curve, keys.Strict()) { Extents = Some((before, after)) }
            : Settled(target, end, now, keys) with { Extents = Some((after, after)) };
    }

    public Option<double> PointExtent => Extents.Map(static extents => extents.To);

    public TrackSample Sample(NodaTime.Duration now) {
        NodaTime.Duration elapsed = NodaTime.Duration.Max(NodaTime.Duration.Zero, now - Start);
        (double before, double after) = Extents.IfNone((1d, 1d));
        Seq<(double Edge, double Velocity, bool Moving)> samples = From.Edges.Zip(Value.Edges, (start, end) => (Start: start * before, End: end * after))
            .Map((edges, index) => edges.Start.CompareTo(edges.End) is 0 ? (Edge: edges.End, Velocity: 0d, Moving: false)
                : _curves.At(index).IfNone(Curve).At(elapsed).Match(
                    Some: at => (Edge: double.Lerp(edges.Start, edges.End, at.Progress),
                        Velocity: double.IsFinite(at.Rate) ? at.Rate * (edges.End - edges.Start) : 0d, Moving: true),
                    None: () => (Edge: edges.End, Velocity: 0d, Moving: false))).Strict();
        double extent = double.Max(0d, samples.Last.Map(static sample => sample.Edge).IfNone(after));
        Seq<double> edges = samples.Scan(0d, (prior, sample) => double.Clamp(sample.Edge, prior, extent)).Tail.Strict();
        bool settled = samples.ForAll(static sample => !sample.Moving);
        TrackPartition shown = settled ? Value : extent is 0d ? TrackPartition.Equal(Value.Count)
            : TrackPartition.FromEdges(edges.Map(edge => (float)(edge / extent)));
        return new(Target, shown, elapsed,
            samples.Zip(edges, static (sample, edge) => sample.Edge.CompareTo(edge) is 0 ? sample.Velocity : 0d).Strict(), settled) {
            PointExtent = Extents.Map(_ => extent),
        };
    }

    public TrackMotion Retarget(Key target, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Retarget(target, to, PointExtent, now, curve, keys);

    public TrackMotion Retarget(Key target, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Retarget(target, TrackPartition.FromWidths(to), Some(Sum(to)), now, curve, keys);

    private TrackMotion Retarget(Key target, TrackPartition to, Option<double> extent, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys) {
        Seq<Key> order = keys.IsEmpty && Keys.Count == to.Count ? Keys : keys.Strict();
        bool sameKeys = Keys == order;
        return (Target == target && Value == to && Curve == curve && sameKeys && PointExtent == extent, curve.Animates && to.Count == Value.Count && sameKeys) switch {
            (true, _) => this,
            (false, false) => AtTarget(),
            (false, true) => Retimed(Sample(now)),
        };

        TrackMotion AtTarget() => Settled(target, to, now, order) with { Extents = extent.Map(points => (points, points)) };

        TrackMotion Retimed(TrackSample sample) {
            double before = sample.PointExtent.IfNone(() => extent.IfNone(1d));
            double after = extent.IfNone(1d);
            double velocityScale = sample.PointExtent.IsNone ? before : 1d;
            Seq<TimingCurve> curves = sample.Value.Edges.Zip(to.Edges, (start, end) => end * after - start * before)
                .Zip(sample.Velocities, (change, rate) => change is 0d ? s_instant : curve.WithVelocity(velocityScale * rate / change)).Strict();
            return curves.ForAll(static item => !item.Animates)
                ? AtTarget() : new TrackMotion(target, sample.Value, to, curves, now, curve, order) { Extents = extent.Map(_ => (before, after)) };
        }
    }

    private static double Sum(Seq<float> widths) => widths.Sum(static width => width is > 0f and < float.PositiveInfinity ? (double)width : 0d);
}
