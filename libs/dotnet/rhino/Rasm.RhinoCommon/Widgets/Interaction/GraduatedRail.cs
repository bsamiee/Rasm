using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Quantities;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Interaction;

internal sealed class GraduatedRail(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer,
    Func<Scalar, Scalar, Rail> rail, Seq<Graduation> divisions, Option<Func<Scalar, ScalarPoint>> place,
    Func<Scalar, Scalar, Primitive> span, Func<Scalar, double, Primitive> bar, Option<(Scalar From, Scalar To)> whole = default,
    bool snapToTrack = true) {
    public WidgetPart Grip => grip;
    public Seq<Motion> Outer => outer;
    public Primitive Span(Scalar from, Scalar to) => span(from, to);
    public Primitive Bar(Scalar at, double half) => bar(at, half);
    public Primitive.Ruler Ticks => new(rail(From, To), divisions) { Ends = false, SnapTo = snapToTrack ? Some(motion.By) : None };

    // --- [VALUES]

    public Scalar Value { get; } = motion.By.Number();

    public Scalar Initial { get; } = motion.By.Initial();

    public Scalar Side => row.Scale.Signed ? (Value < 0d).Choose(-1d, 1d) : 1d;

    public Seq<Landmark> Landmarks { get; } = row.Scale.Landmarks.Strict();

    private Seq<Landmark> Labeled { get; } = toSeq(row.Scale.Landmarks.Filter(static mark => mark.Name.Length > 0).DistinctBy(static mark => mark.At)).Strict();

    private Scalar Size => Value * Side;

    private Scalar Point { get; } = new Scalar.PointAt(grip) / motion.Pace;

    private Scalar Asked => row.Scale.Signed ? Magnitude(motion.By.Requested()) : motion.By.Requested();

    // --- [REACH]

    public Scalar From
        => whole.Map(static range => range.From).IfNone(() => Side * (row.Scale.Low.At, row.Scale.Signed) switch {
            ( > 0d and var low, _) => low,
            (_, true) => 0d,
            ( > double.NegativeInfinity and var low, false) => low,
            _ => Size - 84d * Point,
        });

    public Scalar To => whole.Map(static range => range.To).IfNone(() => Side * (double.IsFinite(row.Scale.High) ? Reach.Min(row.Scale.High.At) : Reach));

    private Scalar Reach => Landmarks.Fold(Size, (held, mark) => held.Max((mark.At < Size + 230d * Point).Choose(mark.At, Size))) + 84d * Point;

    public Option<Primitive> Outside => whole.IsNone && row.Scale.Low > 0d && double.IsFinite(row.Scale.Low) ? Some(Span(0d, Side * row.Scale.Low.At)) : None;

    private Seq<(Limit Limit, bool Upper)> Ends
        => Seq((Limit: row.Scale.Low, Upper: false), (Limit: row.Scale.High, Upper: true)).Filter(static end => double.IsFinite(end.Limit.At));

    public Seq<(Scalar At, Scalar Reached)> Stops
        => Ends.Filter(end => !(row.Scale.Signed && end.Limit.At <= 0d))
            .Map(end => (Side * end.Limit.At, Reached: whole.IsSome || !end.Upper ? 1d : Reach >= end.Limit.At));

    public Primitive Start => place.Map(at => (Primitive)new Primitive.Path(at(Initial))).IfNone(() => Bar(Initial, 2.4d));

    // --- [STATES]

    public Scalar Travelled => Magnitude(Value - Initial) > 1.5d * Point;

    public Scalar Caught => Landmarks.Fold((Scalar)0d, (held, mark) => held.Max(Stands(mark)));

    public Scalar Refused => Passed.Fold((Scalar)0d, static (held, end) => held.Max(end.When));

    public Readout Reading(Readout value, Readout follows) {
        Scalar refused = Refused;
        Scalar caughtValue = Caught * (1d - refused);
        Seq<(Landmark Mark, Scalar When)> named = Labeled.Map(mark => (mark, Stands(mark))).Strict();
        Readout heading = new(value.Runs.Map(run => run switch {
            ReadoutRun.Value { Of: Scalar.Read { Of.Key: var key } } => key == motion.By.Key,
            ReadoutRun.Field { Of.Key: var key } => key == motion.By.Key,
            ReadoutRun.Text or ReadoutRun.Value or ReadoutRun.Displacement => false,
        }
            ? run with { Refused = refused.Max(run.Refused), Accent = caughtValue.Max(run.Accent) }
            : run));
        Readout limits = Passed.Fold(new Readout(), (held, end) => held + (new Readout(end.Limit.Refusal
                .Map(static error => (ReadoutRun)new ReadoutRun.Text($"\n{error.Message}") { Accent = 1d }).ToSeq())
            + new Readout(new ReadoutRun.Text($"\n{LocalText.Of("Limit").Local}  "), new ReadoutRun.Value(end.Limit.At * Side, row.Format))).Shown(end.When));
        Readout caught = named.Fold(new Readout(), static (held, mark) => held + ((Readout)$"\n{mark.Mark.Title}").Shown(mark.When));
        return heading + limits + (caught + follows.Shown(1d - named.Fold((Scalar)0d, static (any, mark) => any.Max(mark.When)))).Shown(1d - refused);
    }

    public Scalar Stands(Landmark mark) => Size.Is(mark.At);

    private static Scalar Magnitude(Scalar value) => value.Max(-value);

    private Seq<(Limit Limit, Scalar When)> Passed
        => row.Scale.Curve is ScaleCurve.Periodic ? []
            : Ends.Map(end => (end.Limit, end.Upper ? Asked > end.Limit.At : Asked < end.Limit.At));

    // --- [NAMES]

    public Seq<Landmark> Nearest(int count) {
        Option<double> held = BoundComponents.For(motion.By).ToOption().Bind(static codec => codec.Values.Head);
        return toSeq(Labeled.OrderBy(mark => held.Map(value => double.Abs((row.Scale.Signed ? double.Abs(value) : value) - mark.At)).IfNone(mark.At))
            .Take(count)).Strict();
    }

    public Option<Seq<Primitive>> Named(IEnumerable<Landmark> marks, Func<Landmark, Scalar> when, int priority, double most)
        => place.Map(at => toSeq(marks).Filter(static mark => mark.Name.Length > 0)
            .Map(mark => (Primitive)new Primitive.Label(((Readout)mark.Title).Shown(when(mark)), at(mark.At * Side)) {
                Places = LabelPlace.Beside, Priority = priority, Most = most, Leads = true,
            }).Strict());

    internal static Option<GraduatedRail> Along(Handle handle, Motion motion, Seq<Motion> outer) {
        WidgetPart grip = handle.Grip;
        Seq<Graduation> graduations = handle.Graduations;
        return from rows in motion.By.Rows.ToOption()
               from row in rows.Head
               let scaling = motion.Spans.IsEmpty ? new ScaleCurve.Linear() : row.Scale.Curve
               from track in motion switch { { Ruled: false } or { MovesPlane: true } => None,
                   _ when handle.Baseline.IsSome => handle.Baseline.Map(place => Straight(grip, motion, row, outer, graduations, new ScaleCurve.Linear(), place)),
                   Motion.Translate { Plane: var plane, Axes: { Single: true } axes }
                       => Some(Straight(grip, motion, row, outer, graduations, scaling, at => ScalarPoint.On(Across(plane, axes), 0d, 0d, motion.Mapped(row, at)))),
                   Motion.Outward outward
                       => Some(Straight(grip, motion, row, outer.Add(outward with { Spans = [(0d, 0d)], FollowsTangent = true }), graduations, scaling,
                           at => new ScalarPoint(0d, 0d, motion.Mapped(row, at)))),
                   Motion.Rotate { Plane: var plane, Axes: { Single: true } axes }
                       => Some(Turned(grip, motion, row, outer, Across(plane, axes), motion.Origin.IfNone(plane.Origin), graduations)),
                   Motion.Scale { Plane: var plane }
                       => Some(Straight(grip, motion, row, outer, graduations, scaling,
                           at => motion.Origin.IfNone(plane.Origin).Toward(ScalarPoint.Of(grip), motion.Mapped(row, at) / motion.Mapped(row, motion.By.Number())))),
                   Motion.Along { Rail: var rail } => Some(Railed(grip, motion, row, outer, graduations, rail)),
                   Motion.Translate or Motion.Rotate => None,
               }
               select track;
    }

    private static GraduatedRail Straight(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, ScaleCurve scaling,
        Func<Scalar, ScalarPoint> place)
        => new(grip, motion, row, outer,
            (from, to) => new Rail(new Primitive.Path(place(from), place(to)), from, to) { Scaling = scaling }, Graded(row, graduations), Some(place),
            (from, to) => new Primitive.Path(place(from), place(to)),
            (at, half) => Barred(new Rail(new Primitive.Path(place(at).Toward(place(at + 1d), -1d), place(at + 1d)), at - 1d, at + 1d), row, at, half));

    private static GraduatedRail Railed(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, Rail rail)
        => new(grip, motion, row, outer, (_, _) => rail, Graded(row, graduations), rail.Place,
            (from, to) => new Primitive.Ruler(rail, []) { Drawn = Some((from, to)), Labeled = false, Ends = false },
            (at, half) => Barred(rail, row, at, half), Some((rail.From, rail.To)), motion.Spans.IsEmpty);

    private static GraduatedRail Turned(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Plane plane, ScalarPoint center, Seq<Graduation> graduations) {
        Scalar radius = ScalarPoint.Of(grip).Distance(center);
        Scalar point = new Scalar.PointAt(grip);
        ScalarPoint At(Scalar at) => center.Around(plane, radius, motion.Mapped(row, at));
        return new(grip, motion, row, outer,
            (from, to) => new Rail(new Primitive.Path(toSeq(Range(0, 129)).Map(i => At(from + (to - from) * (i / 128d)))), from, to) { ByLength = false },
            graduations.IsEmpty ? Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) : graduations, Some<Func<Scalar, ScalarPoint>>(At),
            (from, to) => new Primitive.Sector(plane, radius, motion.Mapped(row, from), motion.Mapped(row, to)) { Origin = Some(center) },
            (at, half) => new Primitive.Path(center.Around(plane, radius - half * point, motion.Mapped(row, at)),
                center.Around(plane, radius + half * point, motion.Mapped(row, at))),
            row.Range.IsValid && double.IsFinite(row.Range.Length)
                ? Some<(Scalar, Scalar)>((row.Scale.Signed ? -row.Range.T1 : row.Range.T0, row.Range.T1))
                : Some<(Scalar, Scalar)>((-double.Pi, double.Pi)));
    }

    private static Primitive.Ruler Barred(Rail rail, ComponentRow row, Scalar at, double half)
        => new(rail, [new Graduation(1d, row.Format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false, Side = RulerSide.Both, Major = half };

    internal static Seq<Graduation> Graded(ComponentRow row, Seq<Graduation> graduations)
        => graduations.IsEmpty ? Graduation.Number(row.Scale.Step > 0d ? (int)-double.Floor(double.Log10(row.Scale.Step)) : 6, row.Format) : graduations;

    internal static Plane Across(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;
}
