using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public enum CameraPacing { Linear, EaseIn, EaseOut, EaseInOut, Hold }

public enum CameraInterpolation { RelativePose, Spline }

public static class CameraPacings {
    extension(CameraPacing pacing) {
        public double Eased(double share)
            => pacing switch {
                CameraPacing.Linear => share,
                CameraPacing.EaseIn => share * share,
                CameraPacing.EaseOut => share * (2d - share),
                CameraPacing.EaseInOut => share * share * (3d - 2d * share),
                CameraPacing.Hold => share switch {
                    >= 1d => 1d,
                    _ => 0d,
                },
            };
    }
}

public sealed record CameraKeyframe(CameraView View) {
    public CameraPacing Departure { get; init; }

    public Option<double> Station { get; init; }
}

public sealed class CameraTrack {

    private readonly Func<double, Fin<CameraView>> _sample;
    private readonly Func<int, Fin<CameraView>> _frame;

    internal CameraTrack(int count, bool closed, Func<double, Fin<CameraView>> sample)
        : this(count, closed, sample, index => sample(Progress(count, closed, index))) { }

    private CameraTrack(int count, bool closed, Func<double, Fin<CameraView>> sample, Func<int, Fin<CameraView>> frame,
        Seq<int> cueFrames = default, Seq<int> cutFrames = default)
        => (Count, IsClosed, _sample, _frame, CueFrames, CutFrames) = (count, closed, sample, frame, cueFrames, cutFrames);

    internal static double Progress(int count, bool closed, int index) => (double)index / int.Max(1, closed ? count : count - 1);

    public int Count { get; }

    public bool IsClosed { get; }

    public Seq<int> CueFrames { get; }

    public Seq<int> CutFrames { get; }

    public Fin<CameraView> At(double progress)
        => (progress, IsClosed) switch {
            (1d, true) => _sample(0d),
            ( >= 0d and <= 1d, _) => _sample(progress),
            _ => Fault.Of(RhinoReason.OutOfRange, progress),
        };

    public Fin<CameraView> Frame(int index) => Conversions.Within(index, Count).Bind(_ => _frame(index));

    public Fin<Seq<CameraView>> Sample() => toSeq(Enumerable.Range(0, Count)).Traverse(Frame).As();

    public CameraTrack Map(Func<CameraView, Fin<CameraView>> change)
        => new(Count, IsClosed, progress => _sample(progress).Bind(change), index => _frame(index).Bind(change), CueFrames, CutFrames);

    // --- [KEYFRAMES]

    public static Fin<CameraTrack> Through(Seq<CameraView> views, int frames)
        => Through(views.Map(static camera => new CameraKeyframe(camera)).Strict(), frames);

    public static Fin<CameraTrack> Through(Seq<CameraKeyframe> keys, int frames, CameraInterpolation interpolation = CameraInterpolation.RelativePose)
        => from cues in Schedule(keys.Map(static key => key.Station), frames)
           from conformed in keys.Traverse(key => key.View.Conformed(keys[0].View).Map(view => key with { View = view })).As()
           let end = frames - 1
           let stations = cues.ToArray()
           let poses = conformed.ToArray()
           let departures = poses.Zip(poses.Skip(1), Departure).ToArray()
           let segments = departures.Select((pace, index) => Between(poses, stations, index, interpolation, pace)).ToArray()
           let cuts = toSeq(departures.Index().Where(static item => item.Item == CameraPacing.Hold).Select(item => stations[item.Index + 1])).Strict()
           select new CameraTrack(frames, closed: false, progress => At(segments, stations, progress * end),
               index => At(segments, stations, index), cues, cuts);

    public static Fin<Seq<int>> Schedule(Seq<Option<double>> stations, int frames) {
        int last = stations.Count - 1;
        int end = frames - 1;
        Seq<(int Cue, double Progress)> anchors = stations
            .Map((station, index) => (Cue: index, Station: station || (index switch {
                0 => Some(0d),
                var slot when slot == last => Some(1d),
                _ => None,
            })))
            .Choose(static key => key.Station.Map(progress => (key.Cue, Progress: progress))).Strict();
        return from count in Fault.Unless(last >= 1 && frames > last, RhinoReason.OutOfRange, (last + 1, frames))
               let pairs = anchors.Zip(anchors.Skip(1)).Strict()
               from ordered in Fault.Unless(anchors is [{ Progress: 0d }, .., { Progress: 1d }]
                   && pairs.ForAll(static pair => pair.First.Progress < pair.Second.Progress), RhinoReason.Invalid, anchors)
               let spans = pairs.Map(pair => (Count: pair.Second.Cue - pair.First.Cue,
                   Start: Frame(pair.First.Progress), End: Frame(pair.Second.Progress))).Strict()
               from distinct in Fault.Unless(spans.ForAll(static span => span.End - span.Start >= span.Count), RhinoReason.Mismatched, (anchors, frames))
               select spans.Bind(static span => toSeq(Enumerable.Range(0, span.Count)
                   .Select(offset => span.Start + (int)((long)(span.End - span.Start) * offset / span.Count)))).Add(end).Strict();

        int Frame(double progress) => int.CreateChecked(double.Round(progress * end, MidpointRounding.AwayFromZero));
    }

    private static CameraPacing Departure(CameraKeyframe start, CameraKeyframe end)
        => start.View.Pose.Lens.Paired(end.View.Pose.Lens, static (_, _) => unit, static (_, _) => unit, static (_, _) => unit).IsSome
            ? start.Departure
            : CameraPacing.Hold;

    private static Func<double, Fin<CameraView>> Between(CameraKeyframe[] keys, int[] stations, int index, CameraInterpolation interpolation,
        CameraPacing pacing) {
        Func<double, Fin<CameraView>> path = interpolation switch {
            CameraInterpolation.RelativePose => keys[index].View.Toward(keys[index + 1].View),
            CameraInterpolation.Spline => Spline(keys, stations, index),
        };
        return share => path(pacing.Eased(share));
    }

    private static Func<double, Fin<CameraView>> Spline(CameraKeyframe[] keys, int[] stations, int index) {
        CameraView start = keys[index].View;
        CameraView end = keys[index + 1].View;
        CameraView before = keys[int.Max(0, index - 1)].View;
        CameraView after = keys[int.Min(keys.Length - 1, index + 2)].View;
        int span = stations[index + 1] - stations[index];
        double entering = (double)span / (stations[index + 1] - stations[int.Max(0, index - 1)]);
        double leaving = (double)span / (stations[int.Min(keys.Length - 1, index + 2)] - stations[index]);
        Func<double, Fin<CameraView>> oriented = start.Toward(end);
        Func<double, Point3d> eye = Curve(before.Pose.Frame.Origin, start.Pose.Frame.Origin, end.Pose.Frame.Origin, after.Pose.Frame.Origin);
        Func<double, Point3d> target = Curve(before.Pose.Target, start.Pose.Target, end.Pose.Target, after.Pose.Target);
        return progress => progress switch {
            0d or 1d => oriented(progress),
            _ => oriented(progress).Bind(view => view.Swung(eye(progress), target(progress))),
        };

        Func<double, Point3d> Curve(Point3d prior, Point3d from, Point3d to, Point3d next) {
            Vector3d displacement = to - from;
            Vector3d entry = (to - prior) * entering;
            Vector3d exit = (next - from) * leaving;
            Vector3d quadratic = 3d * displacement - 2d * entry - exit;
            Vector3d cubic = entry + exit - 2d * displacement;
            return share => from + share * (entry + share * (quadratic + share * cubic));
        }
    }

    private static Fin<CameraView> At(Func<double, Fin<CameraView>>[] segments, int[] stations, double frame) {
        int index = int.Min(segments.Length - 1, System.Array.BinarySearch(stations, (int)frame) switch {
            < 0 and var missing => ~missing - 1,
            var found => found,
        });
        return segments[index](double.Clamp((frame - stations[index]) / (stations[index + 1] - stations[index]), 0d, 1d));
    }

    // --- [PATHS]

    public static Fin<CameraTrack> Orbit(CameraView start, Point3d pivot, Vector3d axis, double sweep, int frames)
        => from count in Fault.Unless(frames >= 2, RhinoReason.OutOfRange, frames)
           from angle in Fault.Unless(sweep is >= -double.Tau and <= double.Tau and not 0d, RhinoReason.OutOfRange, sweep)
           from valid in Fault.Unless(pivot.IsValid && axis.IsValid && !axis.IsTiny()
               && !Vector3d.CrossProduct(start.Pose.Frame.Origin - pivot, axis).IsTiny(), RhinoReason.Invalid, (pivot, axis))
           select new CameraTrack(frames, double.Abs(sweep) is double.Tau,
               share => start with { Pose = start.Pose.Rotated(Transform.Rotation(share * sweep, axis, pivot)) });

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

// --- [RAILS] ---------------------------------------------------------------------------

internal sealed record CameraRail(bool Closed, double Length, Func<double, Fin<Point3d>> Sample) {
    internal bool Cyclic => Closed || Length is 0d;

    internal static Fin<CameraRail> Read(RhinoDoc doc, AnimationPath path)
        => path switch {
            AnimationPath.FromPoints points => Authored(points),
            AnimationPath.FromSamples { Positions: var positions } => Recorded(positions),
            AnimationPath.FromCurve curve => curve.Find(doc).Bind(static found => FromCurve(found.CurveGeometry))
                .Map(rail => curve.Reversed ? rail with { Sample = share => rail.Sample(1d - share) } : rail),
        };

    private static Fin<CameraRail> Authored(AnimationPath.FromPoints path) {
        Seq<Point3d> vertices = path.Vertices;
        return path.Smooth && vertices.Distinct().Take(3).Count() == 3
            ? path.Interpolated(vertices).Bind(curve => {
                using Curve owned = curve;
                return Measured(owned);
            })
            : Through(vertices);
    }

    internal static Fin<CameraRail> FromCurve(Curve curve)
        => curve.TryGetPolyline(out Polyline? polyline) ? Through(toSeq(polyline)) : Measured(curve);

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
               return from position in Sample(eye)
                      from aim in Sample((Closed, eye + ahead) switch {
                          (true, > 1d and var wrapped) => wrapped - 1d,
                          (_, var target) => double.Min(1d, target),
                      })
                      select (position, aim);
           });

    private static Fin<CameraRail> Recorded(Seq<Point3d> points)
        => from good in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let positions = points.ToArray()
           let length = positions.Zip(positions.Skip(1)).Sum(static pair => pair.First.DistanceTo(pair.Second))
           from measured in Fault.Unless(double.IsFinite(length), RhinoReason.OutOfRange, length)
           select new CameraRail(positions.Length > 1 && positions[0] == positions[^1], length, share => {
               double frame = share * (positions.Length - 1);
               int slot = int.Clamp((int)frame, 0, int.Max(0, positions.Length - 2));
               return new Line(positions[slot], positions[int.Min(slot + 1, positions.Length - 1)]).PointAt(frame - slot);
           });

    private static Fin<CameraRail> Through(Seq<Point3d> points)
        => from valid in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let vertices = new[] { points[0] }.Concat(points.Zip(points.Skip(1))
               .Where(static pair => pair.First != pair.Second).Select(static pair => pair.Second)).ToArray()
           let distances = toSeq(vertices.Zip(vertices.Skip(1)).Select(static pair => pair.First.DistanceTo(pair.Second)))
               .Scan(0d, static (length, segment) => length + segment).ToArray()
           from measured in Fault.Unless(double.IsFinite(distances[^1]), RhinoReason.OutOfRange, distances[^1])
           select vertices switch {
               [var only] => new CameraRail(Closed: false, Length: 0d, _ => only),
               _ => new CameraRail(vertices[0] == vertices[^1], distances[^1], share => Interpolate(vertices, distances, share)),
           };

    private static Point3d Interpolate(Point3d[] vertices, double[] distances, double share)
        => share switch {
            <= 0d => vertices[0],
            >= 1d => vertices[^1],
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
                    && points.Select((point, index) => point.DistanceTo(ring.PointAt(zero + double.Tau * index / points.Length)))
                        .All(distance => distance <= tolerance) =>
                    Some<Func<double, Point3d>>(share => ring.PointAt(zero + double.Tau * (share % 1d))),
                _ => None,
            },
            _ => None,
        };

    private static Func<double, Point3d> Keyed(Point3d[] points)
        => System.Array.TrueForAll(points, point => point == points[0])
            ? _ => points[0]
            : share => Looped(points, share * points.Length);

    private static Point3d Looped(Point3d[] points, double position) {
        int current = (int)position % points.Length;
        int next = (current + 1) % points.Length;
        double share = position - double.Floor(position);
        Point3d from = points[current];
        Point3d to = points[next];
        Vector3d start = (to - points[(current + points.Length - 1) % points.Length]) / 2d;
        Vector3d end = (points[(next + 1) % points.Length] - from) / 2d;
        return from + share * (start + share * (3d * (to - from) - 2d * start - end + share * (2d * (from - to) + start + end)));
    }
}
