using Rasm.Editing;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Motion;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TrackMotion {
    private readonly Option<(double From, double To)> _extents;
    private readonly Seq<TimingCurve> _curves;

    public Key Target { get; }
    public TrackPartition From { get; }
    public TrackPartition Value { get; }
    public NodaTime.Duration Start { get; }
    public TimingCurve Curve { get; }
    public Seq<Key> Keys { get; }

    private TrackMotion(Key target, TrackPartition from, TrackPartition to, Option<(double From, double To)> extents, Seq<TimingCurve> curves,
        NodaTime.Duration start, TimingCurve curve, Seq<Key> keys)
        => (Target, From, Value, _extents, _curves, Start, Curve, Keys) = (target, from, to, extents, curves, start, curve, keys.Strict());

    public Option<double> PointExtent => _extents.Map(static held => held.To);

    public static TrackMotion Settled(Key target, TrackPartition partition, NodaTime.Duration now, Seq<Key> keys = default) => Resting(target, partition, None, now, keys);

    public static TrackMotion Between(Key target, TrackPartition from, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Between(target, from, to, None, now, curve, keys);

    public static TrackMotion Between(Key target, Seq<float> from, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default) {
        (TrackPartition start, double before) = TrackPartition.Measured(from);
        (TrackPartition end, double after) = TrackPartition.Measured(to);
        return Between(target, start, end, Some((before, after)), now, curve, keys);
    }

    private static TrackMotion Between(Key target, TrackPartition from, TrackPartition to, Option<(double From, double To)> extents,
        NodaTime.Duration now, TimingCurve curve, Seq<Key> keys)
        => curve.Animates && from.Count == to.Count && (from != to || extents.Exists(static held => held.From.CompareTo(held.To) is not 0))
            ? new(target, from, to, extents, [], now, curve, keys) : Resting(target, to, extents.Map(static held => held.To), now, keys);

    public (TrackPartition Value, Option<double> PointExtent, Seq<double> Velocities, bool Settled) Sample(NodaTime.Duration now) {
        (double before, double after) = _extents.IfNone((1d, 1d));
        NodaTime.Duration elapsed = NodaTime.Duration.Max(NodaTime.Duration.Zero, now - Start);
        Option<(double Progress, double Rate)> shared = _curves.IsEmpty ? Curve.At(elapsed) : None;
        if (_curves.IsEmpty && shared.IsNone)
            return (Value, PointExtent, Value.Edges.Map(static _ => 0d), true);
        Seq<(double Edge, double Velocity, bool Moving)> samples = From.Edges.Zip(Value.Edges, (start, end) => (Start: start * before, End: end * after))
            .Map((edges, index) => (edges.Start.CompareTo(edges.End) is 0 ? None : _curves.IsEmpty ? shared : _curves[index].At(elapsed))
                .Map(at => (Edge: double.Lerp(edges.Start, edges.End, at.Progress), Velocity: double.IsFinite(at.Rate) ? at.Rate * (edges.End - edges.Start) : 0d, Moving: true))
                .IfNone((Edge: edges.End, Velocity: 0d, Moving: false))).Strict();
        double extent = double.Max(0d, samples.Last.Map(static sample => sample.Edge).IfNone(after));
        Seq<double> edges = samples.Scan(0d, (prior, sample) => double.Clamp(sample.Edge, prior, extent)).Tail.Strict();
        bool settled = samples.ForAll(static sample => !sample.Moving);
        return (settled ? Value : extent is 0d ? TrackPartition.Equal(Value.Count) : TrackPartition.FromEdges(edges.Map(edge => (float)(edge / extent))),
            _extents.Map(_ => extent), samples.Zip(edges, static (sample, edge) => sample.Edge.CompareTo(edge) is 0 ? sample.Velocity : 0d).Strict(), settled);
    }

    public TrackMotion Retargeted(Key target, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Retargeted(target, to, PointExtent, now, curve, keys);

    public TrackMotion Retargeted(Key target, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default) {
        (TrackPartition end, double extent) = TrackPartition.Measured(to);
        return Retargeted(target, end, Some(extent), now, curve, keys);
    }

    private TrackMotion Retargeted(Key target, TrackPartition to, Option<double> extent, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys) {
        Seq<Key> order = keys.IsEmpty && Keys.Count == to.Count ? Keys : keys;
        bool alike = Keyed.Same(Keys, order);
        return (Target == target && Value == to && Curve == curve && alike && PointExtent == extent, curve.Animates && to.Count == Value.Count && alike) switch {
            (true, _) => this,
            (false, false) => Resting(target, to, extent, now, order),
            (false, true) => Moved(),
        };

        TrackMotion Moved() {
            (TrackPartition shown, Option<double> points, Seq<double> velocities, _) = Sample(now);
            double before = points.IfNone(() => extent.IfNone(1d));
            double after = extent.IfNone(1d);
            Seq<TimingCurve> curves = shown.Edges.Zip(to.Edges, (start, end) => end * after - start * before)
                .Zip(velocities, (change, rate) => change is 0d ? TimingCurve.Instant : curve.WithVelocity((points.IsNone ? before : 1d) * rate / change)).Strict();
            return curves.ForAll(static item => !item.Animates) ? Resting(target, to, extent, now, order)
                : new TrackMotion(target, shown, to, extent.Map(_ => (before, after)), curves, now, curve, order);
        }
    }

    private static TrackMotion Resting(Key target, TrackPartition partition, Option<double> extent, NodaTime.Duration now, Seq<Key> keys)
        => new(target, partition, partition, extent.Map(static points => (points, points)), [], now, TimingCurve.Instant, keys);
}
