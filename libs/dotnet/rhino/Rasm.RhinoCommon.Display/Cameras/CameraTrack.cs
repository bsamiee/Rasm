using System.ComponentModel;
using Rasm.Editing.Values;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The way of a camera or of what it looks at, as a document stores it")]
public closed record CameraPath {
    public sealed record FromCurve(Guid CurveId) : CameraPath {
        public bool Reversed { get; init; }

        public Fin<CurveObject> Find(RhinoDoc doc)
            => Optional(doc.Objects.FindId(CurveId) as CurveObject)
                .Filter(static curve => curve.Attributes.Space is ActiveSpace.ModelSpace)
                .ToFin(Fault.Of(RhinoReason.Missing, CurveId));
    }

    public sealed record FromPoints(Seq<Point3d> Points) : CameraPath {
        public bool Smooth { get; init; }

        public bool Closed { get; init; }

        [Description("Takes the same time from each point to the next, as points recorded at a steady rate do. The pace is even along the path otherwise")]
        public bool Timed { get; init; }

        private bool RepeatsStart => !Timed && Points.Count > 2 && Points[0] == Points[^1];

        public bool IsClosed => Closed || RepeatsStart;

        public Seq<Point3d> Vertices => RepeatsStart ? Points.Take(Points.Count - 1).Strict() : Points;

        public Fin<FromPoints> Moved(int index, Point3d destination, double tolerance)
            => Conversions.Within(index, Vertices.Count).Bind(_ => Moved(Vertices.Map((point, at) => at == index ? destination : point).Strict(), tolerance));

        public Fin<FromPoints> Moved(Seq<Point3d> vertices, double tolerance) {
            Seq<Point3d> passed = IsClosed ? vertices + vertices.Head.ToSeq() : vertices;
            return Fault.Unless(!vertices.IsEmpty && vertices.ForAll(static point => point.IsValid) && tolerance is >= 0d and < double.PositiveInfinity
                    && passed.Zip(passed.Skip(1)).ForAll(pair => pair.First.DistanceTo(pair.Second) > tolerance), RhinoReason.Invalid, vertices)
                .Map(_ => this with { Points = vertices, Closed = IsClosed });
        }
    }

    [Description("The plan walked over the ground below it, stairs and ramps included, with the eye at this height. The stride is the length over which a step evens out")]
    public sealed record AboveGround(CameraPath Plan, Seq<Guid> Ground, double Height, double Stride) : CameraPath;

    public CameraPath ReversedPath()
        => this switch {
            FromCurve curve => curve with { Reversed = !curve.Reversed },
            FromPoints points => points with { Points = points.Vertices.Rev().Strict(), Closed = points.IsClosed },
            AboveGround walk => walk with { Plan = walk.Plan.ReversedPath() },
        };

    public Fin<CameraRail> Rail(RhinoDoc doc)
        => this switch {
            FromCurve curve => curve.Find(doc).Bind(static found => CameraRail.Of(found.CurveGeometry)).Map(rail => curve.Reversed ? rail.Reversed() : rail),
            FromPoints { Timed: true } points => CameraRail.Recorded(points.Points, points.Closed, doc.ModelAbsoluteTolerance),
            FromPoints points => CameraRail.Through(points.Vertices, points.Smooth, points.IsClosed),
            AboveGround walk => from plan in walk.Plan.Rail(doc)
                                from ground in walk.Ground.Traverse(id => Conversions.Required(doc.Objects.FindId(id)?.Geometry, subject: id)).As()
                                from rail in plan.Above(ground, walk.Height, walk.Stride, doc.ModelAbsoluteTolerance)
                                select rail,
        };
}

public enum CameraInterpolation { RelativePose, Spline }

public sealed record CameraKeyframe(CameraView View) {
    [Description("Pace toward the next key. None holds this view and cuts to it")]
    public Option<Easing> Departure { get; init; } = Some(Easing.Linear);

    [Description("Share of the track the key stands at. Keys without one are spread evenly between those with one")]
    public Option<double> Station { get; init; }
}

[Description("A camera over time. Marks and cuts are shares of the length, so they stay where they are at every rate of frames")]
public sealed class CameraTrack {
    private const double Snap = 1e-12;

    private readonly Func<double, Fin<CameraView>> _at;

    private CameraTrack(NodaTime.Duration length, Func<double, Fin<CameraView>> at, bool closed = false, Seq<double> marks = default, Seq<double> cuts = default)
        => (Length, _at, IsClosed, Marks, Cuts) = (length, at, closed, marks, cuts);

    public NodaTime.Duration Length { get; }

    public bool IsClosed { get; }

    public Seq<double> Marks { get; }

    public Seq<double> Cuts { get; }

    // --- [SAMPLING]

    public Fin<CameraView> At(double share)
        => (share, IsClosed) switch {
            (1d, true) => _at(0d),
            ( >= 0d and <= 1d, _) => _at(share),
            _ => Fault.Of(RhinoReason.OutOfRange, share),
        };

    public Fin<CameraSequence> Sequence(double rate)
        => from valid in Fault.Unless(rate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, rate)
           let intervals = double.Round(Length.TotalSeconds * rate, 6, MidpointRounding.AwayFromZero)
           from counted in Fault.Unless(intervals < System.Array.MaxLength, RhinoReason.OutOfRange, (Length, rate))
           select new CameraSequence(this, rate, intervals);

    public Seq<Seq<CameraView>> Runs(int samples) {
        const double Before = 1e-9;
        double[] cuts = Cuts.ToArray();
        Seq<double> shares = toSeq(Enumerable.Range(0, samples)).Map(index => (double)index / int.Max(1, samples - 1)) + Marks + Cuts + Cuts.Map(static cut => cut - Before);
        return toSeq(shares.Distinct().Order().GroupBy(share => System.Array.BinarySearch(cuts, share) switch { < 0 and var missing => ~missing, var cut => cut + 1 }))
            .Choose(run => toSeq(run).Traverse(At).As().ToOption()).Filter(static run => run.Count > 1).Strict();
    }

    // --- [TIMING]

    public Fin<CameraTrack> Lasting(NodaTime.Duration length) => Timed(length, _at, IsClosed, Marks, Cuts);

    public Fin<CameraTrack> Eased(Easing easing)
        => from inverse in Easing.Validated(easing.Y1, easing.X1, easing.Y2, easing.X2)
           select new CameraTrack(Length, share => _at(Progress(easing, share)), IsClosed,
               Marks.Map(mark => Progress(inverse, mark)).Strict(), Cuts.Map(cut => Progress(inverse, cut)).Strict());

    public Fin<CameraTrack> Paused(double share, NodaTime.Duration hold, NodaTime.Duration ramp = default) {
        double length = Length.TotalSeconds;
        double stop = share * length;
        double slowing = share > 0d ? ramp.TotalSeconds / 2d : 0d;
        double leaving = share < 1d ? ramp.TotalSeconds / 2d : 0d;
        double arrival = stop + slowing;
        double departure = arrival + hold.TotalSeconds;
        double total = length + departure - stop + leaving;
        return from valid in Fault.Unless(share is >= 0d and <= 1d && length > 0d && hold >= NodaTime.Duration.Zero && ramp >= NodaTime.Duration.Zero
                   && slowing <= stop && leaving <= length - stop, RhinoReason.OutOfRange, (share, hold, ramp))
               select new CameraTrack(NodaTime.Duration.FromSeconds(total), at => _at(double.Clamp(Reached(at * total) / length, 0d, 1d)), IsClosed,
                   Marks.Map(Moved).Strict(), Cuts.Map(Moved).Strict());

        double Reached(double time)
            => time < stop - slowing ? time
                : time < arrival ? stop - (arrival - time) * (arrival - time) / (4d * slowing)
                : time <= departure ? stop
                : time < departure + 2d * leaving ? stop + (time - departure) * (time - departure) / (4d * leaving)
                : length - (total - time);

        double Moved(double mark) {
            double passed = mark * length;
            return (passed < stop - slowing ? passed
                : passed <= stop ? arrival - 2d * double.Sqrt(slowing * (stop - passed))
                : passed < stop + leaving ? departure + 2d * double.Sqrt(leaving * (passed - stop))
                : total - (length - passed)) / total;
        }
    }

    // --- [COMPOSITION]

    public CameraTrack Map(Func<CameraView, Fin<CameraView>> change) => new(Length, share => _at(share).Bind(change), IsClosed, Marks, Cuts);

    public Fin<CameraTrack> Then(Func<CameraView, Fin<CameraTrack>> next)
        => from end in At(1d)
           from following in next(end)
           from opening in following.At(0d).Bind(view => view.Conformed(end))
           let total = Length + following.Length
           let joint = total > NodaTime.Duration.Zero ? Length / total : 0d
           let rest = 1d - joint
           let jump = opening.SameFraming(end) ? Seq<double>() : [joint]
           select new CameraTrack(total, share => share + Snap < joint
                   ? At(double.Min(1d, share / joint))
                   : following.At(rest > 0d ? double.Clamp((share - joint) / rest, 0d, 1d) : 1d).Bind(view => view.Conformed(end)),
               marks: (Marks.Map(mark => mark * joint) + following.Marks.Map(mark => joint + mark * rest)).Distinct().Strict(),
               cuts: (Cuts.Map(cut => cut * joint) + jump + following.Cuts.Map(cut => joint + cut * rest)).Distinct().Strict());

    // --- [MOVES]

    public static Fin<CameraTrack> Still(CameraView view, NodaTime.Duration length) => Timed(length, _ => view);

    public static Fin<CameraTrack> Between(CameraView start, CameraView end, NodaTime.Duration length, Easing? easing = null)
        => from goal in end.Conformed(start)
           from track in Timed(length, start.Toward(goal), marks: [0d, 1d])
           from eased in track.Eased(easing ?? Easing.Linear)
           select eased;

    public static Fin<CameraTrack> Orbit(CameraView start, Point3d pivot, Vector3d axis, double sweep, NodaTime.Duration length)
        => from angle in Fault.Unless(double.IsFinite(sweep) && sweep is not 0d, RhinoReason.OutOfRange, sweep)
           from turn in CameraRail.Rotation(start.Frame.Origin, pivot, axis)
           from track in Timed(length, share => start.Rotated(turn(share * sweep)), CameraRail.Whole(sweep))
           select track;

    public static Fin<CameraTrack> Along(CameraView start, CameraRail eye, CameraRail aim, NodaTime.Duration length)
        => Timed(length, share =>
            from location in eye.At(share)
            from target in aim.At(share)
            from view in start.Aimed(location, target)
            select view, eye.IsCyclic && aim.IsCyclic, eye.Marks);

    private static Fin<CameraTrack> Timed(NodaTime.Duration length, Func<double, Fin<CameraView>> at, bool closed = false, Seq<double> marks = default, Seq<double> cuts = default)
        => Fault.Unless(length >= NodaTime.Duration.Zero, RhinoReason.OutOfRange, length).Map(_ => new CameraTrack(length, at, closed, marks, cuts));

    private static double Progress(Easing easing, double share)
        => double.Clamp(easing.At(share).Map(static point => point.Progress).IfNone(share), 0d, 1d);

    // --- [KEYFRAMES]

    public static Fin<CameraTrack> Through(Seq<CameraKeyframe> keys, NodaTime.Duration length,
        CameraInterpolation interpolation = CameraInterpolation.RelativePose, Option<CameraView> format = default)
        => from spans in Spans(keys.Map(static key => key.Station))
           from conformed in keys.Traverse(key => key.View.Conformed(format.IfNone(() => keys[0].View))).As()
           let stations = spans.Bind(static span => toSeq(Enumerable.Range(0, span.Keys))
               .Map(offset => double.Lerp(span.Start, span.End, (double)offset / span.Keys))).Add(spans[^1].End).ToArray()
           let views = conformed.ToArray()
           let departures = keys.Zip(keys.Tail, Departure).ToArray()
           let segments = departures.Select((pace, index) => Segment(views, stations, index, interpolation, pace)).ToArray()
           from track in Timed(length, share => Sampled(segments, stations, share), marks: toSeq(stations).Strict(),
               cuts: toSeq(departures.Index()).Filter(static row => row.Item.IsNone).Map(row => stations[row.Index + 1]).Strict())
           select track;

    public static Fin<Seq<int>> Schedule(Seq<Option<double>> stations, int frames) {
        return from spans in Spans(stations)
               from enough in Fault.Unless(frames >= stations.Count, RhinoReason.OutOfRange, (stations.Count, frames))
               let placed = spans.Map(span => (span.Keys, Start: Frame(span.Start), End: Frame(span.End))).Strict()
               from distinct in Fault.Unless(placed.ForAll(static span => span.End - span.Start >= span.Keys), RhinoReason.Mismatched, (stations, frames))
               select placed.Bind(static span => toSeq(Enumerable.Range(0, span.Keys)
                   .Select(offset => span.Start + (int)((long)(span.End - span.Start) * offset / span.Keys)))).Add(placed[^1].End).Strict();

        int Frame(double station) => int.CreateChecked(double.Round(station * (frames - 1), MidpointRounding.AwayFromZero));
    }

    private static Fin<Seq<(int Keys, double Start, double End)>> Spans(Seq<Option<double>> stations) {
        int last = stations.Count - 1;
        Seq<(int Key, double Station)> anchors = stations.Map((station, index) => (Key: index, Station: station || (index switch {
            0 => Some(0d),
            var slot when slot == last => Some(1d),
            _ => None,
        }))).Choose(static key => key.Station.Map(station => (key.Key, Station: station))).Strict();
        Seq<((int Key, double Station) First, (int Key, double Station) Second)> pairs = anchors.Zip(anchors.Skip(1)).Strict();
        return from several in Fault.Unless(last >= 1, RhinoReason.OutOfRange, stations.Count)
               from ordered in Fault.Unless(anchors is [{ Station: >= 0d }, .., { Station: <= 1d }]
                   && pairs.ForAll(static pair => pair.First.Station < pair.Second.Station), RhinoReason.Invalid, anchors)
               select pairs.Map(static pair => (pair.Second.Key - pair.First.Key, pair.First.Station, pair.Second.Station)).Strict();
    }

    private static Option<Easing> Departure(CameraKeyframe start, CameraKeyframe end) => start.Departure.Filter(_ => start.View.Lens.Alike(end.View.Lens));

    private static Fin<CameraView> Sampled(Func<double, Fin<CameraView>>[] segments, double[] stations, double share) {
        int index = int.Clamp(System.Array.BinarySearch(stations, share + Snap) switch {
            < 0 and var missing => ~missing - 1,
            var found => found,
        }, 0, segments.Length - 1);
        return segments[index](double.Clamp((share - stations[index]) / (stations[index + 1] - stations[index]), 0d, 1d));
    }

    private static Func<double, Fin<CameraView>> Segment(CameraView[] keys, double[] stations, int index, CameraInterpolation interpolation, Option<Easing> pacing) {
        CameraView start = keys[index];
        CameraView end = keys[index + 1];
        return pacing.Match<Func<double, Fin<CameraView>>>(
            Some: easing => {
                Func<double, Fin<CameraView>> path = interpolation switch {
                    CameraInterpolation.RelativePose => start.Toward(end),
                    CameraInterpolation.Spline => Spline(keys, stations, index),
                };
                return share => path(Progress(easing, share));
            },
            None: () => share => share >= 1d ? end : start);
    }

    private static Func<double, Fin<CameraView>> Spline(CameraView[] keys, double[] stations, int index) {
        CameraView start = keys[index];
        CameraView end = keys[index + 1];
        CameraView before = keys[int.Max(0, index - 1)];
        CameraView after = keys[int.Min(keys.Length - 1, index + 2)];
        double span = stations[index + 1] - stations[index];
        double entering = span / (stations[index + 1] - stations[int.Max(0, index - 1)]);
        double leaving = span / (stations[int.Min(keys.Length - 1, index + 2)] - stations[index]);
        Func<double, Fin<CameraView>> oriented = start.Toward(end);
        Func<double, Point3d> eye = Curve(before.Frame.Origin, start.Frame.Origin, end.Frame.Origin, after.Frame.Origin);
        Func<double, Point3d> target = Curve(before.Target, start.Target, end.Target, after.Target);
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
}

[Description("The frames of a track at a rate")]
public sealed class CameraSequence {
    private readonly double _intervals;

    internal CameraSequence(CameraTrack track, double rate, double intervals) {
        (Track, Rate) = (track, rate);
        Count = track.IsClosed ? int.Max(1, (int)double.Round(intervals, MidpointRounding.AwayFromZero)) : (int)intervals + 1;
        _intervals = track.IsClosed ? Count : intervals;
    }

    public CameraTrack Track { get; }

    public double Rate { get; }

    public int Count { get; }

    public NodaTime.Duration Length => NodaTime.Duration.FromSeconds(Count / Rate);

    public Seq<int> Marks => Track.Marks.Map(Index).Strict();

    public Seq<int> Cuts => Track.Cuts.Map(Index).Strict();

    public CameraSequence Map(Func<CameraView, Fin<CameraView>> change) => new(Track.Map(change), Rate, _intervals);

    // --- [FRAMES]

    public Fin<CameraView> Frame(int index) => Conversions.Within(index, Count).Bind(_ => Track.At(Share(index)));

    public Fin<Seq<CameraView>> Frames() => toSeq(Enumerable.Range(0, Count)).Traverse(Frame).As();

    public double Share(int index) => _intervals > 0d ? index / _intervals : 0d;

    public int Index(double share)
        => int.Clamp((int)double.Ceiling(double.Round(share * _intervals, 6, MidpointRounding.AwayFromZero)), 0, Count - 1);
}
