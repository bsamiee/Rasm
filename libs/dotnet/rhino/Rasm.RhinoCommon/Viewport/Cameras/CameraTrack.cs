using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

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

    internal CameraTrack(int count, bool closed, Func<double, Fin<CameraView>> sample, Func<int, Fin<CameraView>>? frame = null,
        Seq<int> cueFrames = default, Seq<int> cutFrames = default)
        => (Count, IsClosed, _sample, _frame, CueFrames, CutFrames) = (count, closed, sample, frame ?? (index => sample(Progress(count, closed, index))), cueFrames, cutFrames);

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

    public static Fin<CameraTrack> Through(Seq<CameraKeyframe> keys, int frames, CameraInterpolation interpolation = CameraInterpolation.RelativePose, Option<CameraView> format = default)
        => from cues in Schedule(keys.Map(static key => key.Station), frames)
           let opening = format.IfNone(() => keys[0].View)
           from conformed in keys.Traverse(key => key.View.Conformed(opening)).As()
           let end = frames - 1
           let stations = cues.ToArray()
           let poses = conformed.ToArray()
           let departures = keys.Zip(keys.Tail, Departure).ToArray()
           let segments = departures.Select((pace, index) => Between(poses, stations, index, interpolation, pace)).ToArray()
           let cuts = toSeq(departures.Index().Where(static item => item.Item is CameraPacing.Hold).Select(item => stations[item.Index + 1])).Strict()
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

    private static Func<double, Fin<CameraView>> Between(CameraView[] keys, int[] stations, int index, CameraInterpolation interpolation,
        CameraPacing pacing) {
        CameraView start = keys[index];
        CameraView end = keys[index + 1];
        Func<double, Fin<CameraView>> path = (pacing, interpolation) switch {
            (CameraPacing.Hold, _) => share => share >= 1d ? end : start,
            (_, CameraInterpolation.RelativePose) => start.Toward(end),
            (_, CameraInterpolation.Spline) => Spline(keys, stations, index),
        };
        return share => path(pacing.Eased(share));
    }

    private static Func<double, Fin<CameraView>> Spline(CameraView[] keys, int[] stations, int index) {
        CameraView start = keys[index];
        CameraView end = keys[index + 1];
        CameraView before = keys[int.Max(0, index - 1)];
        CameraView after = keys[int.Min(keys.Length - 1, index + 2)];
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
           from turn in Rotation(start.Pose.Frame.Origin, pivot, axis)
           select new CameraTrack(frames, double.Abs(sweep) is double.Tau, share => start with { Pose = start.Pose.Rotated(turn(share * sweep)) });

    internal static Fin<Func<double, Transform>> Rotation(Point3d eye, Point3d pivot, Vector3d axis)
        => from radius in Conversions.Present(new Line(pivot, eye)).ToFin(Fault.Of(RhinoReason.Invalid, (eye, pivot)))
           from valid in Fault.Unless(axis.Unitize() && !Vector3d.CrossProduct(radius.UnitTangent, axis).IsTiny(), RhinoReason.Invalid, axis)
           select fun((double angle) => Transform.Rotation(angle, axis, pivot));

    public static Fin<CameraTrack> Flythrough(CameraView start, Curve curve, int frames, Option<double> glance = default)
        => from rail in CameraRail.FromCurve(curve)
           from path in rail.Flight(frames, glance)
           select path.Track(start, frames);

    public static Fin<CameraTrack> Along(CameraView start, Curve eye, Curve target, int frames)
        => from count in Fault.Unless(frames >= 2, RhinoReason.OutOfRange, frames)
           from path in CameraPath.Pair(CameraRail.FromCurve(eye), CameraRail.FromCurve(target))
           select path.Track(start, frames);
}

// --- [RAILS] ---------------------------------------------------------------------------

internal sealed record CameraPath(bool Closed, Func<double, Fin<(Point3d Eye, Point3d Target)>> At) {
    internal CameraTrack Track(CameraView opening, int frames, double scale = 1d)
        => new(frames, Closed, share => At(share).Bind(path => opening.Aimed(path.Eye * scale, path.Target * scale)));

    internal static Fin<CameraPath> Pair(Fin<CameraRail> camera, Fin<CameraRail> target)
        => from eyes in camera
           from targets in target
           select new CameraPath(eyes.Cyclic && targets.Cyclic, share =>
               from eye in eyes.Sample(share)
               from aim in targets.Sample(share)
               select (eye, aim));
}

internal sealed record CameraRail(bool Closed, double Length, Func<double, Fin<Point3d>> Sample) {
    internal bool Cyclic => Closed || Length is 0d;

    internal static Fin<CameraRail> Read(RhinoDoc doc, AnimationPath path)
        => path switch {
            AnimationPath.FromPoints points => Authored(points),
            AnimationPath.FromSamples { Positions: var positions } => Linear(positions, recorded: true),
            AnimationPath.FromCurve curve => curve.Find(doc).Bind(static found => FromCurve(found.CurveGeometry))
                .Map(rail => curve.Reversed ? rail with { Sample = share => rail.Sample(1d - share) } : rail),
        };

    private static Fin<CameraRail> Authored(AnimationPath.FromPoints path) {
        Seq<Point3d> vertices = Vertices(path.Points);
        return path.Smooth && vertices.Distinct().Skip(2).Any()
            ? AnimationPath.FromPoints.Interpolated(vertices).Bind(static curve => {
                using Curve owned = curve;
                return Measured(owned);
            })
            : Linear(vertices, recorded: false);
    }

    internal static Fin<CameraRail> FromCurve(Curve curve)
        => curve switch {
            ArcCurve circular => Circular(circular.Arc),
            _ when curve.TryGetPolyline(out Polyline? line) => Linear(Vertices(toSeq(line)), recorded: false),
            _ => Measured(curve),
        };

    private static Fin<CameraRail> Circular(Arc arc)
        => Fault.Unless(arc.IsValid, RhinoReason.Invalid, arc).Map(_ => new CameraRail(arc.IsCircle, arc.Length, share => arc.PointAt(arc.AngleDomain.ParameterAt(share))));

    private static Seq<Point3d> Vertices(Seq<Point3d> points)
        => points.Head.ToSeq() + points.Zip(points.Skip(1)).Filter(static pair => pair.First != pair.Second).Map(static pair => pair.Second);

    private static Fin<CameraRail> Measured(Curve curve) {
        double length = curve.GetLength();
        return from measured in Fault.Unless(length is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, curve.ObjectType)
               let closed = curve.IsClosed
               from archive in RhinoArchive.FromObject(curve)
               select new CameraRail(closed, length, share => archive.ToObject<Curve>().Bind(copy => {
                   using (copy)
                       return Conversions.Present(copy.PointAtNormalizedLength(share)).ToFin(Fault.Of(RhinoReason.Declined, (copy.ObjectType, share)));
               }));
    }

    internal Fin<CameraPath> Flight(int frames, Option<double> glance)
        => from count in Fault.Unless(frames >= 2 && Length > 0d, RhinoReason.OutOfRange, (frames, Length))
           let ahead = glance.IfNone(1d / frames)
           from look in Fault.Unless(ahead is > 0d and < 1d, RhinoReason.OutOfRange, ahead)
           select new CameraPath(Closed, share => {
               double eye = Closed ? share : share * (1d - ahead);
               return from position in Sample(eye)
                      from aim in Sample((Closed, eye + ahead) switch {
                          (true, > 1d and var wrapped) => wrapped - 1d,
                          (_, var target) => double.Min(1d, target),
                      })
                      select (position, aim);
           });

    private static Fin<CameraRail> Linear(Seq<Point3d> points, bool recorded)
        => from good in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let line = new Polyline(points)
           let length = line.Length
           from measured in Fault.Unless(double.IsFinite(length), RhinoReason.OutOfRange, length)
           let parameter = recorded || line.SegmentCount <= 1 ? fun((double share) => share * line.SegmentCount) : ByDistance(line, length)
           select new CameraRail(line.Count > 1 && line[0] == line[^1], length, share => line.PointAt(parameter(share)));

    private static Func<double, double> ByDistance(Polyline line, double length) {
        double[] distances = toSeq(line.GetSegments()).Scan(0d, static (total, segment) => total + segment.Length).ToArray();
        return share => System.Array.BinarySearch(distances, share * length) switch {
            >= 0 and var index => index,
            var next => ~next - 1 + new Interval(distances[~next - 1], distances[~next]).NormalizedParameterAt(share * length),
        };
    }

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

    private static Func<double, Point3d> Keyed(Point3d[] points) {
        Point3d origin = points[0];
        Interpolator Axis(Func<Vector3d, double> coordinate) => new(points.Select(point => coordinate(point - origin))) { Cyclical = true };
        Interpolator x = Axis(static offset => offset.X);
        Interpolator y = Axis(static offset => offset.Y);
        Interpolator z = Axis(static offset => offset.Z);
        return share => Position(share * points.Length);

        Point3d Position(double t) => origin + new Vector3d(x.InterpolateCatmullRom(t), y.InterpolateCatmullRom(t), z.InterpolateCatmullRom(t));
    }
}
