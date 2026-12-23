using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class GraduatedRail(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer,
    Func<Scalar, Scalar, Rail> rail, Seq<Graduation> divisions, Option<Func<Scalar, ScalarPoint>> place,
    Func<Scalar, Scalar, Primitive> span, Func<Scalar, double, Primitive> bar, Option<(Scalar From, Scalar To)> whole = default,
    bool snapToTrack = true) {
    public WidgetPart Grip => grip;
    public Seq<Motion> Outer => outer;
    internal Bound Binding => motion.By;
    public Primitive Span(Scalar from, Scalar to) => span(from, to);
    public Primitive Bar(Scalar at, double half) => bar(at, half);
    public Primitive.Ruler Ticks => new(rail(From, To), snapToTrack ? divisions : []) {
        Ends = false, Drawn = snapToTrack ? Some((From, To)) : None, SnapTo = snapToTrack ? Some(motion.By) : None,
    };

    // --- [VALUES]

    public Scalar Value { get; } = motion.By.Number();

    public Scalar Initial { get; } = motion.By.Initial();

    public Scalar Side => row.Scale.Signed ? (Value < 0d).Choose(-1d, 1d) : 1d;

    public Seq<Landmark> Landmarks { get; } = row.Scale.Landmarks.Strict();

    private Seq<Landmark> Labeled { get; } = toSeq(row.Scale.Landmarks.Filter(static mark => mark.Name.Length > 0).DistinctBy(static mark => mark.At)).Strict();

    private Scalar Size => row.Scale.Signed ? Magnitude(Value) : Value;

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

    public Option<Primitive> Outside
        => whole.IsNone && row.Scale.Curve is not ScaleCurve.Periodic && row.Scale.Low is { At: > 0d and < double.PositiveInfinity and var low }
            ? Some(Span(0d, Side * low)) : None;

    private Seq<(Limit Limit, bool Upper)> Ends
        => row.Scale.Curve is ScaleCurve.Periodic ? []
            : Seq((Limit: row.Scale.Low, Upper: false), (Limit: row.Scale.High, Upper: true)).Filter(static end => double.IsFinite(end.Limit.At));

    public Seq<(Scalar At, Scalar Reached)> Stops
        => Ends.Filter(end => !(row.Scale.Signed && end.Limit.At <= 0d))
            .Map(end => (Side * end.Limit.At, Reached: whole.IsSome || !end.Upper ? 1d : Reach >= end.Limit.At));

    public Primitive Start => place.Map(at => (Primitive)new Primitive.Path(at(Initial))).IfNone(() => Bar(Initial, 2.4d));

    // --- [STATES]

    public Scalar Travelled => Magnitude(Delta(Value - Initial)) > 1.5d * Point;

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

    public Scalar Stands(Landmark mark) => Delta(Size - mark.At).Is(0d);

    private Scalar Delta(Scalar change)
        => row.Scale.Curve is ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var turn }
            ? Wrapped(change * (double.Tau / turn)) * (turn / double.Tau) : change;

    private static Scalar Wrapped(Scalar angle) {
        Scalar unit = 1d;
        return unit.Sine(angle).Arctangent(unit.Cosine(angle));
    }

    private static Scalar Magnitude(Scalar value) => value.Max(-value);

    private Seq<(Limit Limit, Scalar When)> Passed
        => Ends.Map(end => (end.Limit, end.Upper ? Asked > end.Limit.At : Asked < end.Limit.At));

    // --- [NAMES]

    public Seq<Landmark> Nearest(int count) {
        Option<double> held = BoundComponents.For(motion.By).ToOption().Bind(static codec => codec.Values.Head);
        return toSeq(Labeled.OrderBy(mark => held.Map(value => Distance(value, mark.At)).IfNone(mark.At))
            .Take(count)).Strict();

        double Distance(double value, double at) {
            double change = (row.Scale.Signed ? double.Abs(value) : value) - at;
            return double.Abs(row.Scale.Curve is ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var turn }
                ? double.Ieee754Remainder(change, turn) : change);
        }
    }

    public Option<Seq<Primitive>> Named(IEnumerable<Landmark> marks, Func<Landmark, Scalar> when, int priority, double most)
        => place.Map(at => toSeq(marks).Filter(static mark => mark.Name.Length > 0)
            .Map(mark => (Primitive)new Primitive.Label(((Readout)mark.Title).Shown(when(mark)), at(mark.At * Side)) {
                Places = LabelPlace.Beside, Priority = priority, Most = most, Leads = true,
            }).Strict());

    // --- [TRACKS]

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

    private static GraduatedRail Railed(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, Rail rail) {
        bool direct = motion.Spans.IsEmpty;
        Option<(Scalar From, Scalar To)> range = direct ? Some(rail.Domain) :
            Conversions.Present(row.Range.IsValid && double.IsFinite(row.Range.Length), (From: (Scalar)row.Range.T0, To: (Scalar)row.Range.T1));
        Option<Rail> ticks = motion.Calibration(rail, row);
        Rail track = ticks.IfNone(rail);
        Scalar At(Scalar value) => ticks.IsSome ? value : motion.Mapped(row, value);
        return new(grip, motion, row, outer, (_, _) => track, Graded(row, graduations), track.Place.Map<Func<Scalar, ScalarPoint>>(place => value => place(At(value))),
            (from, to) => new Primitive.Ruler(track, []) { Drawn = Some((At(from), At(to))), Labeled = false, Ends = false },
            (at, half) => Barred(track, row, At(at), half), range, ticks.IsSome);
    }

    private static GraduatedRail Turned(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Plane plane, ScalarPoint center, Seq<Graduation> graduations) {
        ScalarPoint anchor = grip.Frame switch {
            PartFrame.Model { Plane.Origin: var at } => at,
            PartFrame.Sized { Plane.Origin: var at } => at,
            PartFrame.Facing { Origin: var at } => at,
        };
        Scalar Along(Vector3d axis) => (anchor.X - center.X) * axis.X + (anchor.Y - center.Y) * axis.Y + (anchor.Z - center.Z) * axis.Z;
        Scalar x = Along(plane.XAxis);
        Scalar y = Along(plane.YAxis);
        ScalarPoint origin = center.Offset(plane, 0d, 0d, Along(plane.ZAxis));
        Scalar radius = (x.Power(2d) + y.Power(2d)).Power(0.5d);
        Scalar initial = grip.Motions.Exists(held => ReferenceEquals(held, motion)) ? 0d
            : motion.Mapped(row, BoundComponents.For(motion.By).ToOption().Bind(static codec => codec.Values.Head)
                .Map(static value => (Scalar)value).IfNone(() => motion.By.Number()));
        Scalar phase = y.Arctangent(x) - initial;
        Option<Circle> circle = (origin, radius, phase) switch {
            ( { X: Scalar.Constant a, Y: Scalar.Constant b, Z: Scalar.Constant c }, Scalar.Constant size, Scalar.Constant angle) =>
                Ring(new Point3d(a.Amount, b.Amount, c.Amount), size.Amount, angle.Amount),
            _ => None,
        };
        Scalar point = new Scalar.PointAt(grip);
        Scalar Angle(Scalar at) => phase + motion.Mapped(row, at);
        ScalarPoint At(Scalar at) => origin.Around(plane, radius, Angle(at));
        Option<Rail> analytic = circle.Bind(ring => motion.Calibration(Rail.Around(ring), row));
        return new(grip, motion, row, outer,
            (from, to) => analytic.IfNone(() => new Rail(new Primitive.Path(toSeq(Range(0, 129)).Map(i => At(from + (to - from) * (i / 128d)))), from, to) {
                ByLength = false,
            }),
            graduations.IsEmpty ? Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) : graduations, Some<Func<Scalar, ScalarPoint>>(At),
            (from, to) => new Primitive.Sector(plane, radius, Angle(from), Angle(to)) { Origin = Some(origin) },
            (at, half) => new Primitive.Path(origin.Around(plane, radius - half * point, Angle(at)),
                origin.Around(plane, radius + half * point, Angle(at))),
            row.Range.IsValid && double.IsFinite(row.Range.Length)
                ? Some<(Scalar, Scalar)>((row.Scale.Signed ? -row.Range.T1 : row.Range.T0, row.Range.T1))
                : Some<(Scalar, Scalar)>((-double.Pi, double.Pi)));

        Option<Circle> Ring(Point3d at, double size, double angle) {
            Plane axis = plane with { Origin = at };
            bool turned = axis.Rotate(angle, axis.ZAxis);
            Circle ring = new(axis, size);
            return Conversions.Present(turned && ring.IsValid, ring);
        }
    }

    private static Primitive.Ruler Barred(Rail rail, ComponentRow row, Scalar at, double half)
        => new(rail, [new Graduation(1d, row.Format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false, Side = RulerSide.Both, Major = half };

    internal static Seq<Graduation> Graded(ComponentRow row, Seq<Graduation> graduations)
        => graduations.IsEmpty ? (row.Scale.Step > 0d ? Graduation.AtLeast(row.Scale.Step, row.Format) : Graduation.Number(6, row.Format)) : graduations;

    internal static Plane Across(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;
}
