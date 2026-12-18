using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public enum CameraPacing { Linear, EaseIn, EaseOut, EaseInOut, Hold }

public enum CameraInterpolation { RelativePose, Spline }

public sealed record CameraKeyframe(CameraView View) {
    public CameraPacing Departure { get; init; }

    public Option<double> Station { get; init; }
}

public sealed class CameraTrack {

    private readonly Func<double, Fin<CameraView>> _sample;
    private readonly Func<int, Fin<CameraView>> _frame;

    internal CameraTrack(int count, bool closed, Func<double, Fin<CameraView>> sample, Func<int, Fin<CameraView>>? frame = null) {
        (Count, IsClosed, _sample, _frame) = (count, closed, sample, frame ?? (index => sample(Progress(count, closed, index))));
    }

    internal static double Progress(int count, bool closed, int index) => (double)index / int.Max(1, closed ? count : count - 1);

    public int Count { get; }

    public bool IsClosed { get; }

    public Fin<CameraView> At(double progress)
        => progress is >= 0d and <= 1d ? _sample(IsClosed && progress == 1d ? 0d : progress) : Fault.Of(RhinoReason.OutOfRange, progress);

    public Fin<CameraView> Frame(int index)
        => index >= 0 && index < Count
            ? _frame(index)
            : Fault.Of(RhinoReason.OutOfRange, index);

    public Fin<Seq<CameraView>> Sample()
        => toSeq(Enumerable.Range(0, Count)).Traverse(Frame).As();

    public CameraTrack Map(Func<CameraView, Fin<CameraView>> change)
        => new(Count, IsClosed, progress => _sample(progress).Bind(change), index => _frame(index).Bind(change));

    public static Fin<CameraTrack> Through(Seq<CameraView> views, int frames)
        => Through(views.Map(static camera => new CameraKeyframe(camera)).Strict(), frames);

    public static Fin<CameraTrack> Through(Seq<CameraKeyframe> keys, int frames, CameraInterpolation interpolation = CameraInterpolation.RelativePose)
        => from count in Fault.Unless(keys.Count >= 2 && frames >= keys.Count, RhinoReason.OutOfRange, (keys.Count, frames))
           let end = frames - 1
           from frameAt in Stations(keys, end)
           let poses = keys.ToArray()
           let segments = Enumerable.Range(0, poses.Length - 1).Select(index => Between(poses, frameAt, index, interpolation)).ToArray()
           select new CameraTrack(frames, closed: false,
               progress => At(segments, frameAt, progress * end), index => At(segments, frameAt, index));

    private static Fin<int[]> Stations(Seq<CameraKeyframe> keys, int end) {
        int last = keys.Count - 1;
        var anchors = keys.Map((key, index) => (index, Station: key.Station || (index switch {
            0 => Some(0d),
            var slot when slot == last => Some(1d),
            _ => None,
        }))).Choose(static key => key.Station.Map(progress => (Cue: key.index, Progress: progress))).ToArray();
        var pairs = anchors.Zip(anchors.Skip(1)).ToArray();
        return from ordered in Fault.Unless(anchors[0].Progress == 0d && anchors[^1].Progress == 1d
                   && pairs.All(static pair => pair.First.Progress < pair.Second.Progress), RhinoReason.Invalid, anchors)
               let intervals = pairs.Select(pair => (
                   Count: pair.Second.Cue - pair.First.Cue,
                   Start: int.CreateChecked(double.Round(pair.First.Progress * end)),
                   End: int.CreateChecked(double.Round(pair.Second.Progress * end)))).ToArray()
               from distinct in Fault.Unless(intervals.All(static span => span.End - span.Start >= span.Count),
                   RhinoReason.Mismatched, (anchors, end + 1L))
               select intervals.SelectMany(static span => Enumerable.Range(0, span.Count)
                   .Select(offset => span.Start + (int)((long)(span.End - span.Start) * offset / span.Count))).Append(end).ToArray();
    }

    private static Func<double, Fin<CameraView>> Between(CameraKeyframe[] keys, int[] stations, int index, CameraInterpolation interpolation) {
        CameraKeyframe start = keys[index];
        CameraView end = keys[index + 1].View;
        return start.Departure is CameraPacing.Hold
            || !start.View.Pose.Lens.Paired(end.Pose.Lens, static (_, _) => true, static (_, _) => true, static (_, _) => true).IfNone(false)
            ? progress => progress < 1d ? start.View : end
            : Eased(interpolation == CameraInterpolation.Spline
                ? Spline(keys, stations, index) : start.View.Toward(end), start.Departure);
    }

    private static Func<double, Fin<CameraView>> Spline(CameraKeyframe[] keys, int[] stations, int index) {
        CameraView start = keys[index].View;
        CameraView end = keys[index + 1].View.In(start.Unit);
        CameraView before = keys[int.Max(0, index - 1)].View.In(start.Unit);
        CameraView after = keys[int.Min(keys.Length - 1, index + 2)].View.In(start.Unit);
        int span = stations[index + 1] - stations[index];
        double entering = (double)span / (stations[index + 1] - stations[int.Max(0, index - 1)]);
        double leaving = (double)span / (stations[int.Min(keys.Length - 1, index + 2)] - stations[index]);
        Func<double, Fin<CameraView>> oriented = start.Toward(end);
        Func<double, Point3d> eye = Curve(before.Pose.Frame.Origin, start.Pose.Frame.Origin, end.Pose.Frame.Origin, after.Pose.Frame.Origin);
        Func<double, Point3d> target = Curve(before.Pose.Target, start.Pose.Target, end.Pose.Target, after.Pose.Target);
        return progress => progress is 0d or 1d ? oriented(progress) : oriented(progress).Bind(view => {
            Point3d at = eye(progress);
            Point3d aim = target(progress);
            return Fault.Unless(at.IsValid && aim.IsValid && !(aim - at).IsTiny(), RhinoReason.Invalid, (at, aim))
                .Map(_ => view with { Pose = view.Pose with { Frame = view.Pose.Frame with { Origin = at }, Target = aim } });
        });

        Func<double, Point3d> Curve(Point3d prior, Point3d from, Point3d to, Point3d next) {
            Vector3d displacement = to - from;
            Vector3d entry = (to - prior) * entering;
            Vector3d exit = (next - from) * leaving;
            Vector3d quadratic = 3d * displacement - 2d * entry - exit;
            Vector3d cubic = entry + exit - 2d * displacement;
            return share => from + share * (entry + share * (quadratic + share * cubic));
        }
    }

    private static Func<double, Fin<CameraView>> Eased(Func<double, Fin<CameraView>> at, CameraPacing pace)
        => pace switch {
            CameraPacing.EaseIn => share => at(share * share),
            CameraPacing.EaseOut => share => at(share * (2d - share)),
            CameraPacing.EaseInOut => share => at(share * share * (3d - 2d * share)),
            _ => at,
        };

    private static Fin<CameraView> At(Func<double, Fin<CameraView>>[] segments, int[] stations, double frame) {
        int match = System.Array.BinarySearch(stations, (int)frame);
        int index = int.Min(segments.Length - 1, match < 0 ? ~match - 1 : match);
        return segments[index](double.Clamp((frame - stations[index]) / (stations[index + 1] - stations[index]), 0d, 1d));
    }

    public static Fin<CameraTrack> Orbit(CameraView start, Point3d pivot, Vector3d axis, double sweep, int frames)
        => from count in Fault.Unless(frames >= 2, RhinoReason.OutOfRange, frames)
           from angle in Fault.Unless(sweep is >= -double.Tau and <= double.Tau and not 0d, RhinoReason.OutOfRange, sweep)
           from valid in Fault.Unless(pivot.IsValid && axis.IsValid && !axis.IsTiny()
               && !Vector3d.CrossProduct(start.Pose.Frame.Origin - pivot, axis).IsTiny(), RhinoReason.Invalid, (pivot, axis))
           select new CameraTrack(frames, double.Abs(sweep) == double.Tau, share => {
               Transform rotation = Transform.Rotation(share * sweep, axis, pivot);
               CameraPose pose = start.Pose;
               Plane oriented = new(rotation * pose.Frame.Origin, rotation * pose.Frame.XAxis, rotation * pose.Frame.YAxis);
               CameraLens lens = pose.Lens is CameraLens.TwoPoint twoPoint ? twoPoint with { Up = rotation * twoPoint.Up } : pose.Lens;
               return start with { Pose = new CameraPose(oriented, rotation * pose.Target, lens) };
           });

    public static Fin<CameraTrack> Flythrough(CameraView start, Curve curve, int frames, Option<double> glance = default)
        => from rail in CameraRail.FromCurve(curve)
           from path in rail.Flight(frames, glance)
           select new CameraTrack(frames, rail.Closed, share => path(share).Bind(points => start.Aimed(points.Eye, points.Target)));

    public static Fin<CameraTrack> Along(CameraView start, Curve eye, Curve target, int frames)
        => from count in Fault.Unless(frames >= 2, RhinoReason.OutOfRange, frames)
           from cameras in CameraRail.FromCurve(eye)
           from targets in CameraRail.FromCurve(target)
           select new CameraTrack(frames, cameras.Closed && targets.Closed, share =>
               from location in cameras.Sample(share)
               from aim in targets.Sample(share)
               from camera in start.Aimed(location, aim)
               select camera);

}

// --- [PATHS] ---------------------------------------------------------------------------

internal sealed record CameraRail(bool Closed, double Length, Func<double, Fin<Point3d>> Sample) {
    internal bool Cyclic => Closed || Length == 0d;

    internal static Fin<CameraRail> Read(RhinoDoc doc, AnimationPath path)
        => path switch {
            AnimationPath.FromPoints { Points: var points } => Through(points),
            AnimationPath.FromSamples { Positions: var positions } => Recorded(positions),
            AnimationPath.FromCurve { CurveId: var id, Reversed: var reverse } => Optional(doc.Objects.FindId(id))
                .Filter(static found => found.Attributes.Space == ActiveSpace.ModelSpace)
                .Bind(static found => Optional(found.Geometry as Curve))
                .ToFin(Fault.Of(RhinoReason.Missing, id))
                .Bind(FromCurve)
                .Map(rail => reverse ? rail with { Sample = share => rail.Sample(1d - share) } : rail),
        };

    internal static Fin<CameraRail> FromCurve(Curve curve)
        => curve.TryGetPolyline(out Polyline? polyline) ? Through(toSeq(polyline))
            : Measured(curve);

    private static Fin<CameraRail> Measured(Curve curve) {
        double length = curve.GetLength();
        return from measured in Fault.Unless(length is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, curve.ObjectType)
               let copy = curve.DuplicateCurve()
               select new CameraRail(copy.IsClosed, length, share => Conversions.Present(copy.PointAtNormalizedLength(share))
                   .ToFin(Fault.Of(RhinoReason.Declined, (copy.ObjectType, share))));
    }

    internal Fin<Func<double, Fin<(Point3d Eye, Point3d Target)>>> Flight(int frames, Option<double> glance)
        => from count in Fault.Unless(frames >= 2 && Length > 0d, RhinoReason.OutOfRange, (frames, Length))
           let ahead = glance.IfNone(1d / frames)
           from look in Fault.Unless(ahead is > 0d and < 1d, RhinoReason.OutOfRange, ahead)
           select fun((double share) => {
               double eye = Closed ? share : share * (1d - ahead);
               double target = eye + ahead;
               return from position in Sample(eye)
                      from aim in Sample(Closed && target > 1d ? target - 1d : double.Min(1d, target))
                      select (position, aim);
           });

    private static Fin<CameraRail> Recorded(Seq<Point3d> points)
        => from good in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let positions = points.ToArray()
           let length = positions.Zip(positions.Skip(1)).Sum(static pair => pair.First.DistanceTo(pair.Second))
           from measured in Fault.Unless(double.IsFinite(length), RhinoReason.OutOfRange, length)
           select new CameraRail(positions.Length > 1 && positions[0] == positions[^1], length, share => {
               double frame = share * (positions.Length - 1);
               int slot = int.Min((int)frame, positions.Length - 1);
               return slot == positions.Length - 1 ? positions[slot] : new Line(positions[slot], positions[slot + 1]).PointAt(frame - slot);
           });

    private static Fin<CameraRail> Through(Seq<Point3d> points)
        => from valid in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let vertices = new[] { points[0] }.Concat(points.Zip(points.Skip(1))
               .Where(static pair => pair.First != pair.Second).Select(static pair => pair.Second)).ToArray()
           let distances = toSeq(vertices.Zip(vertices.Skip(1)).Select(static pair => pair.First.DistanceTo(pair.Second)))
               .Scan(0d, static (length, segment) => length + segment).ToArray()
           from measured in Fault.Unless(double.IsFinite(distances[^1]), RhinoReason.OutOfRange, distances[^1])
           select vertices.Length == 1
               ? new CameraRail(false, 0d, _ => vertices[0])
               : new CameraRail(vertices[0] == vertices[^1], distances[^1], share => Interpolate(vertices, distances, share));

    private static Point3d Interpolate(Point3d[] vertices, double[] distances, double share)
        => (share, vertices.Length) switch {
            ( <= 0d, _) or (_, 1) => vertices[0],
            ( >= 1d, _) => vertices[^1],
            _ => System.Array.BinarySearch(distances, share * distances[^1]) switch {
                >= 0 and var exact => vertices[exact],
                var next => new Line(vertices[~next - 1], vertices[~next])
                    .PointAt((share * distances[^1] - distances[~next - 1]) / (distances[~next] - distances[~next - 1])),
            },
        };

    internal static Fin<Func<double, Point3d>> Keyed(Seq<Point3d> points, double tolerance)
        => Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
            .Map(_ => points.ToArray())
            .Map(vertices => Orbit(vertices, tolerance).IfNone(() => Keyed(vertices)));

    private static Option<Func<double, Point3d>> Orbit(Point3d[] points, double tolerance)
        => points switch {
            [var first, var second, var third, ..] => new Circle(first, second, third) switch {
                var ring when ring.IsValid && ring.ClosestParameter(first, out double zero)
                    && points.Select((point, index) => point.DistanceTo(ring.PointAt(zero + Math.Tau * index / points.Length)))
                        .All(distance => distance <= tolerance) =>
                    Some<Func<double, Point3d>>(share => ring.PointAt(zero + Math.Tau * (share == 1d ? 0d : share))),
                _ => None,
            },
            _ => None,
        };

    private static Func<double, Point3d> Keyed(Point3d[] points)
        => points.Length == 1 || System.Array.TrueForAll(points, point => point == points[0]) ? _ => points[0]
            : share => (share * points.Length) switch {
                var index => At(points, (int)index, index - (int)index),
            };

    private static Point3d At(Point3d[] points, int index, double share) {
        int current = index % points.Length;
        int next = (current + 1) % points.Length;
        Point3d from = points[current];
        Point3d to = points[next];
        Vector3d start = (to - points[current == 0 ? points.Length - 1 : current - 1]) / 2d;
        Vector3d end = (points[(next + 1) % points.Length] - from) / 2d;
        return from + share * (start + share * (3d * (to - from) - 2d * start - end + share * (2d * (from - to) + start + end)));
    }
}
