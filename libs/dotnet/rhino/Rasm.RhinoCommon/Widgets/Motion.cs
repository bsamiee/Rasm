using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum CurveSnaps {
    None = (int)rhino_snap_curve_flags.none,
    Near = (int)rhino_snap_curve_flags.near,
    Tangent = (int)rhino_snap_curve_flags.tangent,
    Perpendicular = (int)rhino_snap_curve_flags.perpendicular,
    Quadrant = (int)rhino_snap_curve_flags.quadrant,
    Drawn = (int)rhino_snap_curve_flags.drawn,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Axes {
    public static readonly Axes X = new(1u);
    public static readonly Axes Y = new(2u);
    public static readonly Axes XY = new(X.Mask | Y.Mask);
    public static readonly Axes Z = new(4u);
    public static readonly Axes ZX = new(Z.Mask | X.Mask);
    public static readonly Axes YZ = new(Y.Mask | Z.Mask);
    public static readonly Axes XYZ = new(XY.Mask | Z.Mask);

    internal uint Mask { get; }

    internal bool Single => uint.IsPow2(Mask);

    internal Seq<T> Of<T>(T x, T y, T z)
        => Seq((X.Mask, Value: x), (Y.Mask, Value: y), (Z.Mask, Value: z)).Filter(row => (Mask & row.Mask) is not 0u).Map(static row => row.Value).Strict();

    internal Seq<Vector3d> Along(Plane plane) => Of(plane.XAxis, plane.YAxis, plane.ZAxis);
}

[SmartEnum]
public sealed partial class CurveExtent {
    public static readonly CurveExtent Segment = new(rhino_snap_curve_extent.segment);
    public static readonly CurveExtent Infinite = new(rhino_snap_curve_extent.infinite);
    public static readonly CurveExtent Ray = new(rhino_snap_curve_extent.ray);

    internal rhino_snap_curve_extent Lowered { get; }
}

public closed record RailShape {
    public sealed record Geometry(Curve Curve) : RailShape;
    public sealed record Path(Primitive.Path Value) : RailShape;
    public sealed record Circular(Arc Arc) : RailShape;
    public sealed record Stationed : RailShape {
        public Seq<(double Share, Point3d Point)> Stations { get; }

        internal Stationed(Seq<(double Share, Point3d Point)> stations) => Stations = stations;
    }
}

public sealed record Rail {
    public RailShape Shape { get; }
    public Scalar From { get; init; }
    public Scalar To { get; init; }
    public ScaleCurve Scaling { get; init; } = new ScaleCurve.Linear();
    public bool ByLength { get; init; } = true;

    private readonly Lazy<Curve>? _curve;

    public Rail(Curve curve, Scalar from, Scalar to) : this(new RailShape.Geometry(curve), from, to) { }

    public Rail(Primitive.Path path, Scalar from, Scalar to) : this(new RailShape.Path(path), from, to) { }

    private Rail(RailShape shape, Scalar from, Scalar to) {
        (Shape, From, To) = (shape, from, to);
        _curve = shape switch {
            RailShape.Circular { Arc: var arc } => new(() => new ArcCurve(arc)),
            RailShape.Stationed { Stations: var stations } => new(() => Stationed(stations)),
            RailShape.Geometry or RailShape.Path => null,
        };
    }

    public static Rail Around(Circle circle) => Along(new Arc(circle, double.Tau));

    public static Rail Along(Arc arc) => new(new RailShape.Circular(arc), 0d, arc.Angle);

    public static Option<Rail> Through(Seq<(double At, Point3d Point)> stations)
        => from first in stations.Head
           from last in stations.Last
           let range = new Interval(first.At, last.At)
           where range.Length is not 0d && double.IsFinite(range.Length)
           let samples = stations.Map(station => (Share: range.NormalizedParameterAt(station.At), station.Point)).Strict()
           where samples.ForAll(static station => station.Point.IsValid)
               && samples.Zip(samples.Tail).ForAll(static pair => pair.First.Point != pair.Second.Point && pair.Second.Share > pair.First.Share)
           select new Rail(new RailShape.Stationed(samples), first.At, last.At) { ByLength = false };

    private static PolylineCurve Stationed(Seq<(double Share, Point3d Point)> stations) {
        PolylineCurve curve = new(stations.Map(static station => station.Point));
        stations.ToIterable().Iter((station, index) => curve.SetParameter(index, station.Share));
        return curve;
    }

    // --- [PLACES]

    private Fin<Curve> Shaped()
        => Shape switch {
            RailShape.Geometry { Curve: { Disposed: false } curve } => curve,
            RailShape.Circular or RailShape.Stationed => Fixed(),
            RailShape.Geometry or RailShape.Path => Fault.Of(RhinoReason.Unavailable, Shape),
        };

    internal Curve Fixed() => _curve?.Value ?? throw new InvalidOperationException();

    private Interval Warped(ScalarScope scope) => new(Scaling.Warped(From.Value(scope)), Scaling.Warped(To.Value(scope)));

    private Fin<double> Share(Interval range, double value)
        => range.Length is 0d ? 0d : Scaling.Warped(value) switch {
            var at when double.IsFinite(range.Length) && double.IsFinite(at - range.T0) => range.NormalizedParameterAt(at),
            _ => Fault.Of(RhinoReason.OutOfRange, (range, value)),
        };

    internal Fin<T> OnCurve<T>(ScalarScope scope, Func<Curve, Fin<T>> read) {
        return Shape is RailShape.Path { Value: var path } ? WithPath(path) : Shaped().Bind(read);

        Fin<T> WithPath(Primitive.Path path) {
            using Curve? curve = Traced(path, scope);
            return curve is null ? Fault.Of(RhinoReason.Missing, path) : read(curve);
        }
    }

    private static Curve? Traced(Primitive.Path path, ScalarScope scope) => path.CurveThrough(path.Through.Map(place => place.Value(scope)).Strict());

    internal IO<Option<GuideConstraint>> Constraint(ScalarScope scope)
        => (Shape is RailShape.Path { Value: var path }
            ? Scopes.Acquired(IO.lift(() => Optional(Traced(path, scope))))
            : IO.lift(() => Shaped().ToOption())).Map(curve => curve.Map<GuideConstraint>(static geometry => new GuideConstraint.OnGeometry(geometry)));

    public Fin<Plane> At(double value, Option<ScalarScope> scope = default) {
        ScalarScope evaluated = scope.IfNone(ScalarScope.Still);
        return OnCurve(evaluated, curve => Located(evaluated, curve, value));
    }

    internal Fin<Plane> Located(ScalarScope scope, Curve curve, double value)
        => Share(Warped(scope), value).Map(share => {
            double at = curve.IsClosed ? share - double.Floor(share) : double.Clamp(share, 0d, 1d);
            double parameter = ByLength && curve.NormalizedLengthParameter(at, out double length) ? length : curve.Domain.ParameterAt(at);
            Vector3d tangent = curve.TangentAt(parameter);
            Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent);
            return new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across);
        });

    private Fin<double> Closest(ScalarScope scope, Curve curve, Point3d to, double current)
        => from parameter in curve.ClosestPoint(to, out double found) ? Fin.Succ(found) : Fault.Of(RhinoReason.Declined, to)
           let fraction = ByLength && curve.GetLength() is > 0d and var whole
               ? parameter > curve.Domain.T0 ? curve.GetLength(new Interval(curve.Domain.T0, parameter)) / whole : 0d
               : curve.Domain.NormalizedParameterAt(parameter)
           let range = Warped(scope)
           from near in curve.IsClosed ? Share(range, current) : fraction
           let share = fraction + double.Round(near - fraction, MidpointRounding.AwayFromZero)
           from _ in Fault.Unless(double.IsFinite(range.Length) && double.IsFinite(share), RhinoReason.OutOfRange, (range, share))
           select Scaling.Unwarped(range.ParameterAt(share));

    internal Fin<double> Moved(ScalarScope scope, double value, Point3d start, Point3d end, bool snapped)
        => OnCurve(scope, curve => (snapped ? end : Located(scope, curve, value).Map(frame => frame.Origin + (end - start)))
            .Bind(at => Closest(scope, curve, at, value)));

    internal Option<Func<Scalar, ScalarPoint>> Place
        => !ByLength || Scaling is not ScaleCurve.Linear ? None : Shape switch {
            RailShape.Circular { Arc: var arc } => Polar(arc),
            RailShape.Geometry { Curve: { Disposed: false } curve } when curve.TryGetArc(out Arc arc) => Polar(arc),
            RailShape.Geometry { Curve: { Disposed: false } curve } when curve.IsLinear()
                => Some<Func<Scalar, ScalarPoint>>(at => ((ScalarPoint)curve.PointAtStart).Toward(curve.PointAtEnd, Shared(at))),
            RailShape.Geometry or RailShape.Path or RailShape.Stationed => None,
        };

    internal (ScalarPoint Start, ScalarPoint End) Ends
        => Shape switch {
            RailShape.Geometry { Curve: var curve } => (curve.PointAtStart, curve.PointAtEnd),
            RailShape.Path { Value: var path } => (path.Through.Head.IfNone(ScalarPoint.Origin), (path.Closed ? path.Through.Head : path.Through.Last).IfNone(ScalarPoint.Origin)),
            RailShape.Circular { Arc: var arc } => (arc.StartPoint, arc.EndPoint),
            RailShape.Stationed { Stations: var stations } => (stations[0].Point, stations[stations.Count - 1].Point),
        };

    private Func<Scalar, ScalarPoint> Polar(Arc arc) => at => ScalarPoint.Polar(arc.Plane, arc.Radius, arc.StartAngle + arc.Angle * Shared(at));

    private Scalar Shared(Scalar at) => (at - From) / (To - From);
}

public closed record Motion {
    public abstract Bound By { get; init; }
    public Seq<(Scalar From, Scalar To)> Spans { get; init; }
    public Option<ScalarPoint> Origin { get; init; }
    public bool GripFrame { get; init; }
    public bool Ruled { get; init; } = true;

    public sealed record Translate(Bound By, Plane Plane, Axes Axes) : Motion;

    public sealed record Rotate(Bound By, Plane Plane) : Motion {
        public Axes Axes { get; init; } = Axes.Z;

        internal Option<Circle> Turning(ScalarScope scope, Point3d at)
            => Framed(scope).ToOption().Bind<Circle>(frame => Orbit(new Line(frame.Origin, Axes.Along(frame)[0]), at)
                is GuideConstraint.OnCircle circle ? circle.Circle : None);
    }

    public sealed record Scale(Bound By, Plane Plane, Axes Axes) : Motion;

    public sealed record Along(Bound By, Rail Rail) : Motion {
        public bool FollowsTangent { get; init; }
    }

    public sealed record Outward(Bound By, Rail Rail, Plane Plane) : Motion {
        public bool FollowsTangent { get; init; }

        internal Fin<Plane> Station(ScalarScope scope, Option<Point3d> touched)
            => Rail.OnCurve(scope, curve =>
               from parameter in touched.Match<Fin<double>>(
                   Some: at => curve.ClosestPoint(at, out double closest) ? closest : Fault.Of(RhinoReason.Declined, at),
                   None: () => curve.Domain.ParameterAt(0.31d))
               select new Plane(curve.PointAt(parameter), curve.TangentAt(parameter), Plane.ZAxis));
    }

    public Motion Times(Scalar factor)
        => factor is Scalar.Constant { Amount: 1d } ? this : this with {
            Spans = (Spans + By.Rows.Map(rows => rows.Skip(Spans.Count).Map(static row => (From: (Scalar)row.Range.T0, To: (Scalar)row.Range.T1))).IfFail([]))
                .Map(span => (From: factor * span.From, To: factor * span.To)).Strict(),
        };

    private (Plane Frame, Axes Axes) Basis
        => this switch {
            Translate move => (move.Plane, move.Axes),
            Rotate turn => (turn.Plane, turn.Axes),
            Scale scale => (scale.Plane, scale.Axes),
            Along => (Plane.WorldXY, Axes.X),
            Outward => (Plane.WorldXY, Axes.Z),
        };

    internal Plane Frame => Basis.Frame;

    internal bool MovesPlane => By is Bound<Plane> && this is Translate or Rotate or Scale;

    // --- [TRACKS]

    private static Interval Reach(ComponentRow row) => new(row.Scale.Curve.Warped(row.Range.T0), row.Scale.Curve.Warped(row.Range.T1));

    internal Scalar Mapped(ComponentRow row, Scalar value, int index = 0)
        => (from span in Spans.At(index)
            let reach = Reach(row)
            select double.IsNormal(reach.Length) ? span.From + (span.To - span.From) * ((row.Scale.Curve.Warped(value) - reach.T0) / reach.Length) : span.From).IfNone(value);

    private double Unmapped(ScalarScope scope, ComponentRow row, double held, int index, double amount)
        => Spans.At(index).Map(span => {
            Interval reach = Reach(row);
            Interval placed = new(span.From.Value(scope), span.To.Value(scope));
            return double.IsNormal(reach.Length) && double.IsNormal(placed.Length)
                ? Conversions.Present(row.Scale.Curve.Unwarped(reach.ParameterAt(placed.NormalizedParameterAt(amount)))).IfNone(held) : held;
        }).IfNone(amount);

    internal Scalar Pace
        => (from span in Spans.Head
            from row in By.Rows.ToOption().Bind(static rows => rows.Head)
            let slope = (span.To - span.From) / row.Range.Length
            select slope.Max(-slope)).IfNone(1d);

    // --- [PLACEMENT]

    private Fin<Seq<(ComponentRow Row, double Value, double Amount)>> Held(ScalarScope scope)
        => By.Rows.Map(rows => rows.Map((row, index) => {
            double value = scope.Component(By, index);
            return (Row: row, Value: value, Amount: Mapped(row, value, index).Value(scope));
        }).Strict());

    private Plane Stated(ScalarScope scope) => Origin.Map(origin => Frame with { Origin = origin.Value(scope) }).IfNone(() => Frame);

    private Fin<Plane> Posed(ScalarScope scope)
        => By.Rows.Bind(rows => BoundComponents.With(Plane.WorldXY, rows.Map((_, index) => scope.Component(By, index))));

    internal Fin<Plane> Framed(ScalarScope scope) => MovesPlane && this is not Scale ? Posed(scope) : Stated(scope);

    private Vector3d Spread(Seq<double> amounts) {
        double neutral = this is Scale ? 1d : 0d;
        uint mask = Basis.Axes.Mask;
        return new(Amount(Axes.X), Amount(Axes.Y), Amount(Axes.Z));

        double Amount(Axes axis) => (mask & axis.Mask) is 0u ? neutral : (amounts.At(System.Numerics.BitOperations.PopCount(mask & (axis.Mask - 1u))) || amounts.Last).IfNone(neutral);
    }

    private static Transform InverseRotation(Vector3d angles) => Transform.RotationZYX(-angles.Z, -angles.Y, -angles.X);

    private Fin<Transform> Composed(ScalarScope scope, Plane frame, Vector3d amounts)
        => this switch {
            Translate => Transform.Translation(Transform.PlaneToPlane(Plane.WorldXY, frame) * amounts),
            Rotate => Transform.PlaneToPlane(Plane.WorldXY, frame) * InverseRotation(amounts).Transpose() * Transform.PlaneToPlane(frame, Plane.WorldXY),
            Scale => Transform.Scale(frame, amounts.X, amounts.Y, amounts.Z),
            Along { Rail: var rail, FollowsTangent: var follows } => rail.At(amounts.X, scope).Map(station =>
                Transform.Translation(station.Origin - frame.Origin) * (follows ? Transform.Rotation(frame.XAxis, station.XAxis, frame.Origin) : Transform.Identity)),
            Outward { FollowsTangent: var follows } outward => outward.Station(scope, None).Map(station =>
                Transform.Translation(amounts.Z * station.ZAxis) * (follows ? Transform.PlaneToPlane(Plane.WorldXY, station) : Transform.Identity)),
        };

    internal Fin<Transform> Placed(ScalarScope scope)
        => MovesPlane ? Posed(scope).Map(pose => Transform.PlaneToPlane(Stated(scope), pose))
            : Held(scope).Bind(held => Composed(scope, Stated(scope), Spread(held.Map(static row => row.Amount))));

    // --- [SOLVING]

    private Fin<Seq<double>> Solved(ScalarScope scope, Plane frame, Seq<double> amounts, Point3d start, Point3d end, bool snapped) {
        Transform local = Transform.PlaneToPlane(frame, Plane.WorldXY);
        Vector3d held = Spread(amounts);
        Vector3d pressed = local * (start - frame.Origin);
        Vector3d reached = local * (end - frame.Origin);
        return this switch {
            Translate => Components(held + reached - pressed),
            Rotate { Axes: { Single: true } axes } =>
                Conversions.Present(Vector3d.VectorAngle(pressed, reached, new Plane(Point3d.Origin, axes.Along(Plane.WorldXY)[0])))
                    .Map(angle => Components(held).Map(current => current + double.Ieee754Remainder(angle, double.Tau)))
                    .ToFin(Fault.Of(RhinoReason.Declined, (start, end, frame))),
            Rotate => from _ in Fault.Unless(!pressed.IsTiny() && !reached.IsTiny(), RhinoReason.Declined, (start, end, frame))
                      from angles in Angles(InverseRotation(held) * Transform.Rotation(pressed, reached, Point3d.Origin).Transpose(), held)
                      select Components(angles),
            Scale { Axes: var axes } when amounts is [var factor] => axes.Along(Plane.WorldXY).Fold(Vector3d.Zero, (sum, axis) => sum + pressed * axis * axis) switch {
                var radial when radial.Length > Rhino.RhinoMath.ZeroTolerance => Seq(factor * (reached * radial / radial.SquareLength)),
                _ => amounts,
            },
            Scale => Components(new Vector3d(Stretched(held.X, pressed.X, reached.X), Stretched(held.Y, pressed.Y, reached.Y), Stretched(held.Z, pressed.Z, reached.Z))),
            Along { Rail: var rail } => rail.Moved(scope, held.X, start, end, snapped).Map(static at => Seq(at)),
            Outward outward => outward.Station(scope, Some(start)).Map(station => Seq(held.Z + (end - start) * station.ZAxis)),
        };

        Seq<double> Components(Vector3d solved) => Basis.Axes.Of(solved.X, solved.Y, solved.Z);

        static double Stretched(double factor, double from, double to) => double.Abs(from) > Rhino.RhinoMath.ZeroTolerance ? factor * (to / from) : factor;
    }

    private static Fin<Vector3d> Angles(Transform inverse, Vector3d held) {
        return inverse.GetYawPitchRoll(out double yaw, out double pitch, out double roll)
            ? Nearer(Near(-roll, -pitch, -yaw), Near(double.Pi - roll, double.Pi + pitch, double.Pi - yaw))
            : Fault.Of(RhinoReason.Declined, inverse);

        Vector3d Near(double x, double y, double z)
            => held + new Vector3d(
                double.Ieee754Remainder(x - held.X, double.Tau), double.Ieee754Remainder(y - held.Y, double.Tau), double.Ieee754Remainder(z - held.Z, double.Tau));

        Vector3d Nearer(Vector3d first, Vector3d second) => (second - held).SquareLength < (first - held).SquareLength ? second : first;
    }

    public Fin<Seq<double>> Moved(ScalarScope scope, Point3d start, Point3d end, bool snapped = false)
        => MovesPlane
            ? from pose in Posed(scope)
              let frame = this is Scale ? Stated(scope) : pose
              from amounts in Solved(scope, frame, [], start, end, snapped)
              from change in Composed(scope, frame, Spread(amounts))
              from moved in Carried(pose, change)
              from values in BoundComponents.Of(moved)
              select values
            : from held in Held(scope)
              from amounts in Solved(scope, Stated(scope), held.Map(static row => row.Amount), start, end, snapped)
              select held.Map((row, index) => amounts.At(index).Map(amount => Unmapped(scope, row.Row, row.Value, index, amount)).IfNone(row.Value)).Strict();

    private static Fin<Plane> Carried(Plane pose, Transform change) => pose.Transform(change) ? pose : Fault.Of(RhinoReason.Declined, change);

    public IO<Option<GuideConstraint>> Path(ScalarScope scope, Point3d at)
        => Framed(scope).ToOption().Map(frame => this switch {
            Translate { Axes: var axes } => IO.pure(Spanned(at, axes.Along(frame))),
            Rotate { Axes: { Single: true } axes } => IO.pure(Some(Orbit(new Line(frame.Origin, axes.Along(frame)[0]), at))),
            Rotate => at.DistanceTo(frame.Origin) switch {
                > Rhino.RhinoMath.ZeroTolerance and var radius => IO.pure(Some<GuideConstraint>(new GuideConstraint.OnSphere(new Sphere(frame.Origin, radius)))),
                _ => IO.pure(Option<GuideConstraint>.None),
            },
            Scale { Axes.Single: false } when BoundComponents.For(By).ToOption().Exists(static codec => codec.Count is 1)
                => IO.pure(Conversions.Present<GuideConstraint>(at.DistanceTo(frame.Origin) > Rhino.RhinoMath.ZeroTolerance, new GuideConstraint.OnLine(new Line(frame.Origin, at)))),
            Scale { Axes: var axes } => IO.pure(Spanned(frame.Origin, axes.Along(frame))),
            Along { Rail: var rail } => rail.Constraint(scope),
            Outward outward => IO.pure(outward.Station(scope, Some(at)).ToOption().Map<GuideConstraint>(station => new GuideConstraint.OnLine(new Line(at, station.ZAxis)))),
        }).IfNone(static () => IO.pure(Option<GuideConstraint>.None));

    private static GuideConstraint Orbit(Line axis, Point3d at) {
        Point3d center = axis.ClosestPoint(at, limitToFiniteSegment: false);
        Vector3d radius = at - center;
        return radius.Length > Rhino.RhinoMath.ZeroTolerance
            ? new GuideConstraint.OnCircle(new Circle(new Plane(center, radius, Vector3d.CrossProduct(axis.Direction, radius)), radius.Length))
            : new GuideConstraint.OnPlane(new Plane(axis.From, axis.Direction));
    }

    private static Option<GuideConstraint> Spanned(Point3d at, Seq<Vector3d> axes)
        => axes switch {
            [var along] => new GuideConstraint.OnLine(new Line(at, along)),
            [var first, var second] => new GuideConstraint.OnPlane(new Plane(at, first, second)),
            _ => None,
        };

    // --- [TIMING]

    private static readonly Seq<(Easing Easing, rhino_easing Lowered)> s_easings = [
        (Easing.Linear, rhino_easing.linear),
        (Easing.EaseIn, rhino_easing.ease_in),
        (Easing.EaseOut, rhino_easing.ease_out),
        (Easing.EaseInOut, rhino_easing.ease_in_out),
    ];

    private static readonly TimingCurve s_reduced = new Timing().At(MotionLevel.Less).Move;

    internal static Fin<rhino_transition> Timed(TimingCurve timing, bool lessMotion)
        => (timing, lessMotion) switch {
            (TimingCurve.Instant, _) => new rhino_transition(),
            (TimingCurve.Spring or TimingCurve.Decay, true) => Timed(s_reduced, lessMotion: false),
            (TimingCurve.Eased { Length: var length, Easing: var easing }, _) => new rhino_transition {
                seconds = length.TotalSeconds,
                easing = s_easings.Find(row => row.Easing == easing).Map(static row => row.Lowered).IfNone(rhino_easing.bezier),
                x1 = easing.X1,
                y1 = easing.Y1,
                x2 = easing.X2,
                y2 = easing.Y2,
            },
            (TimingCurve.Spring { Response: var response, Bounce: var bounce, Rest: var rest, Initial: var initial }, _) => new rhino_transition {
                seconds = response.TotalSeconds,
                easing = rhino_easing.spring,
                bounce = (float)bounce,
                velocity = initial,
                rest = (float)rest,
            },
            (TimingCurve.Decay { HalfLife: var half, Rest: var rest, Initial: var initial }, _) => new rhino_transition {
                seconds = half.TotalSeconds,
                easing = rhino_easing.decay,
                velocity = initial,
                rest = (float)rest,
            },
        };
}

public sealed record Drag(params Seq<Motion> Motions) {
    private static readonly Guide s_guide = new();

    public Guide Guide { get; init; } = s_guide;
    public Option<ScalarPoint> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Seq<(Scalar When, Bound Of)> Joins { get; init; }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<SnapCurve> SnapCurves { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<Guid> Previews { get; init; }
    public Option<Bound> Pressure { get; init; }

    internal Option<(Seq<Factor> Steps, Metric Pitch)> Scrub { get; init; }

    public bool GridSnap { get; init; }
    public Option<(Seq<Graduation> Steps, bool Enabled)> Ruling { get; init; }

    public Drag Lanes(Seq<Factor> steps, Metric pitch) => this with { Scrub = Some((steps.Strict(), pitch)) };

    internal Fin<double> Scrubbed(Point3d motion, Option<SolvedTheme> theme)
        => from lanes in Scrub.ToFin(Fault.Of(RhinoReason.Missing, this))
           from points in (theme.Map(held => held.Points(lanes.Pitch)) | (lanes.Pitch is Metric.Points absolute ? Some(absolute.Value) : Option<float>.None))
               .ToFin(Fault.Of(RhinoReason.Missing, lanes.Pitch))
           from pitch in Factor.Validated(points)
           from bound in Motions.Head.ToFin(Fault.Of(RhinoReason.Missing, Motions))
           from rows in bound.By.Rows
           from row in rows.Head.ToFin(Fault.Of(RhinoReason.Missing, bound.By.Key))
           from result in row.Scale.Scrubbed(motion.X, motion.Y, motion.Z, pitch, pitch, lanes.Steps)
           select result.Value.At;

    public static implicit operator Drag(Motion motion) => new(motion);

    public Drag Under(Drag shared)
        => this with {
            Guide = Guide == s_guide ? shared.Guide : Guide,
            Base = Base | shared.Base,
            Distance = Distance | shared.Distance,
            Joins = Joins + shared.Joins,
            SnapPoints = SnapPoints + shared.SnapPoints,
            SnapCurves = SnapCurves + shared.SnapCurves,
            ConstructionPoints = ConstructionPoints + shared.ConstructionPoints,
            Previews = Previews + shared.Previews,
            Pressure = Pressure | shared.Pressure,
            Scrub = Scrub | shared.Scrub,
            GridSnap = GridSnap || shared.GridSnap,
            Ruling = Ruling | shared.Ruling,
        };

    // --- [PATHS]

    private IO<Option<GuideConstraint>> Path(ScalarScope scope, Point3d at)
        => Motions switch {
            [var motion] => motion.Path(scope, at),
            [var first, ..] => first.Path(scope, at).Map(guide => Freedom(guide, at)).Bind(initial => Motions.Tail.FoldM(initial, (held, motion) =>
                held.IsNone ? IO.pure(held) : motion.Path(scope, at).Map(guide =>
                from left in held
                from right in Freedom(guide, at)
                from aligned in (left, right) switch {
                    (GuideConstraint.OnLine a, GuideConstraint.OnLine b) => a.Line.Direction.IsParallelTo(b.Line.Direction) is not 0
                        ? Some(left) : new GuideConstraint.OnPlane(new Plane(at, a.Line.Direction, b.Line.Direction)),
                    (GuideConstraint.OnPlane a, GuideConstraint.OnLine b) when b.Line.Direction.IsPerpendicularTo(a.Plane.ZAxis) => left,
                    (GuideConstraint.OnLine a, GuideConstraint.OnPlane b) when a.Line.Direction.IsPerpendicularTo(b.Plane.ZAxis) => right,
                    (GuideConstraint.OnPlane a, GuideConstraint.OnPlane b) when a.Plane.ZAxis.IsParallelTo(b.Plane.ZAxis) is not 0 => left,
                    _ => None,
                }
                select aligned))),
            _ => IO.pure(Option<GuideConstraint>.None),
        };

    private static Option<GuideConstraint> Freedom(Option<GuideConstraint> constraint, Point3d at)
        => constraint.Bind(held => held switch {
            GuideConstraint.OnLine { Line: var line } when line.Length > Rhino.RhinoMath.ZeroTolerance
                => Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(at, line.Direction))),
            GuideConstraint.OnPlane or GuideConstraint.OnCircle { Circle.IsValid: true } or GuideConstraint.OnArc { Arc.IsValid: true }
                => held.Frame(at).Map<GuideConstraint>(static plane => new GuideConstraint.OnPlane(plane)),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.TryGetPlane(out Plane flat) && flat.IsValid
                => new GuideConstraint.OnPlane(flat with { Origin = at }),
            GuideConstraint.OnLine or GuideConstraint.OnCircle or GuideConstraint.OnArc or GuideConstraint.OnGeometry
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane
                or GuideConstraint.OnVirtualPlane => None,
        });

    // --- [WRITES]

    internal IO<(PointRequest Request, Func<PointPick, IO<Unit>> Commit)> Requested(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme)
        => Guide.Constraint.Match(Some: static guide => IO.pure(Some(guide)), None: () => Path(scope, anchor))
            .Map(path => Request(doc, scope, anchor, moment, together, theme, path));

    private (PointRequest Request, Func<PointPick, IO<Unit>> Commit) Request(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme,
        Option<GuideConstraint> path) {
        Point3d basis = Base.Map(place => place.Value(scope)).IfNone(anchor);
        Option<RhinoView> view = Optional(doc.Views.ActiveView);
        Option<Vector3d> along = path.Bind(constraint => constraint switch {
            GuideConstraint.OnLine line => Some(line.Line.UnitTangent),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.ClosestPoint(anchor, out double at) => Some(curve.TangentAt(at)),
            GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnPlane or GuideConstraint.OnSphere or GuideConstraint.OnCylinder
                or GuideConstraint.OnGeometry or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        });
        Option<DraftingAids> aids = GridSnap ? view.Map(static active => DraftingAids.Current(active.ActiveViewport)) : None;
        Option<Func<Point3d, Point3d>> grid = aids.Bind(held => path.Bind(constraint => constraint switch {
            GuideConstraint.OnPlane { Plane: var plane } => held.Lattice(plane).Map<Func<Point3d, Point3d>>(lattice => point =>
                lattice.Plane.RemapToPlaneSpace(point, out Point3d local)
                    ? lattice.Plane.PointAt(Rounded(local.X, lattice.Spacing), Rounded(local.Y, lattice.Spacing), local.Z) : point),
            GuideConstraint.OnLine or GuideConstraint.OnGeometry { Geometry: Curve } when Motions is [Motion.Translate or Motion.Along]
                && (constraint is not GuideConstraint.OnGeometry { Geometry: Curve curve } || curve.IsLinear())
                => along.Bind(held.Lattice).Map<Func<Point3d, Point3d>>(line => point => {
                    double projected = line.ClosestParameter(point);
                    return point + (Rounded(projected) - projected) * line.Direction;
                }),
            GuideConstraint.OnLine or GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnSphere or GuideConstraint.OnCylinder
                or GuideConstraint.OnGeometry or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        }));
        static double Rounded(double value, double spacing = 1d) => spacing * double.Round(value / spacing, MidpointRounding.AwayFromZero);
        Option<Func<System.Drawing.Point, EditPhase, IO<Unit>>> lanes =
            from settings in Scrub
            from active in view
            from motion in Motions.Head
            let viewport = active.ActiveViewport
            let origin = viewport.WorldToClient(anchor)
            let tangent = along.Map(direction => viewport.WorldToClient(anchor + direction) - origin).IfNone(Vector2d.Zero)
            let reversed = motion.Spans.Head.Exists(span => span.To.Value(scope) < span.From.Value(scope))
                ^ (motion is Motion.Along slide && slide.Rail.To.Value(scope) < slide.Rail.From.Value(scope))
            let axis = tangent.Length > Rhino.RhinoMath.ZeroTolerance ? tangent * ((reversed ? -1d : 1d) / tangent.Length) : new Vector2d(1d, 0d)
            let dpi = active.DisplayPipeline.DpiScale
            let initial = scope.Component(motion.By, 0)
            let encoding = BoundComponents.For(motion.By).Map(held => (Codec: held, Tail: held.Values(motion.By).Tail.Strict()))
            select new Func<System.Drawing.Point, EditPhase, IO<Unit>>((at, phase) => {
                Vector2d delta = (new Point2d(at.X, at.Y) - origin) / dpi;
                Point3d travel = new(initial, delta * axis, double.Abs(delta.X * axis.Y - delta.Y * axis.X));
                Fin<IO<Unit>> write = Scrubbed(travel, theme).Bind(value => encoding.Bind(held => held.Codec.Written(motion.By, [value, .. held.Tail], phase)));
                return IO.lift(write).Flatten();
            });
        IO<Unit> Follow(Point3d point, Option<System.Drawing.Point> window, Option<PointSnap> snap, HeldKey keys, bool typed, EditPhase phase) {
            bool exact = typed || snap.Exists(static held => held.Mode is not OsnapModes.None || held.At.IsSome);
            Option<Point3d> guided = exact || SnapCurves.IsEmpty || !Guide.Permits.HasFlag(GuidePermits.ObjectSnap) ? None
                : from client in window
                  from port in Optional(doc.Views.ActiveView).Map(static active => active.ActiveViewport)
                  from candidate in ClosestSnap(scope, basis, point, port, client)
                  select candidate;
            bool snapped = exact || guided.IsSome;
            bool gridded = !snapped && !keys.HasFlag(HeldKey.Option) && grid.IsSome;
            Option<(RhinoViewport Viewport, HeldKey Keys)> ruler = Ruling.IsSome && !snapped && !gridded
                ? view.Map(active => (active.ActiveViewport, keys)) : None;
            return together(snapped ? Moved(scope, anchor, guided.IfNone(point), phase, snapped: true)
                : lanes.Bind(scrub => window.Map(at => scrub(at, phase))).IfNone(() => Moved(scope, anchor,
                    gridded ? grid.Map(project => project(point)).IfNone(point) : point, phase, snapped: gridded, ruling: ruler)));
        }

        return (new PointRequest {
            Guide = Guide with { Constraint = path },
            Base = Some(basis),
            Distance = Distance,
            On = moment,
            SnapPoints = SnapPoints,
            ConstructionPoints = ConstructionPoints,
            Handlers = [PointHandler.MouseMove(move => Follow(move.At, move.WindowPoint, move.Snap, move.Keys, move.Typed.IsSome, EditPhase.Preview))],
        }, pick => HeldKeys.Read.Bind(keys => Follow(pick.Point, pick.WindowPoint, pick.Snap, keys, pick.WindowPoint.IsNone, EditPhase.Commit)));
    }

    private Option<Point3d> ClosestSnap(ScalarScope scope, Point3d origin, Point3d point, RhinoViewport port, System.Drawing.Point client) {
        Point2d cursor = new(client.X, client.Y);
        double radius = ModelAidSettings.OsnapPickboxRadius * (port.ParentView?.DisplayPipeline.DpiScale ?? 1d);
        Plane plane = port.ConstructionPlane();
        return Closest(SnapCurves.Bind(curve => curve.Candidates(scope, origin, point, plane)), radius * radius,
            candidate => port.WorldToClient(candidate) is { IsValid: true } projected ? projected.DistanceToSquared(cursor) : double.PositiveInfinity);
    }

    private static Option<T> Closest<T>(Seq<T> candidates, double radius, Func<T, double> distance) where T : struct
        => candidates.Map(value => (Value: Some(value), Distance: distance(value))).Filter(hit => hit.Distance <= radius)
            .DefaultIfEmpty().MinBy(static hit => hit.Distance).Value;

    internal IO<Unit> Moved(ScalarScope scope, Point3d start, Point3d end, EditPhase phase, bool snapped = false,
        Option<(RhinoViewport Viewport, HeldKey Keys)> ruling = default)
        => IO.lift(Motions.Map(static (motion, index) => (Motion: motion, Index: index))
                .FoldM((Scope: scope, Start: start, End: end, Writes: Seq<IO<Unit>>()), (outer, step) => Carried(outer, step, phase, snapped, ruling)).As())
            .Bind(static outer => outer.Writes.MapM(static write => write))
            .Map(static _ => unit);

    private Fin<(ScalarScope Scope, Point3d Start, Point3d End, Seq<IO<Unit>> Writes)> Carried(
        (ScalarScope Scope, Point3d Start, Point3d End, Seq<IO<Unit>> Writes) outer, (Motion Motion, int Index) step, EditPhase phase, bool snapped,
        Option<(RhinoViewport Viewport, HeldKey Keys)> ruling)
        => from codec in BoundComponents.For(step.Motion.By)
           from rows in codec.Rows(step.Motion.By)
           from asked in step.Motion.Moved(outer.Scope, outer.Start, outer.End, snapped)
           let last = step.Index == Motions.Count - 1
           let values = asked.Map((value, index) =>
               (last && rows.Count is 1 ? ruling.Bind(active => Ruling.Map(rule =>
                    Ruled(step.Motion, outer.Scope, outer.Start, rows[index], value, active, rule))) : None)
               .IfNone(() => rows[index].Scale.Nearest(value).At)).ToArray()
           from write in codec.Written(step.Motion.By, values, phase)
           let moved = Holding(outer.Scope, step.Motion.By, values)
           from carried in last
               ? (outer.Start, outer.End)
               : (Returned(step.Motion, outer.Scope), Returned(step.Motion, moved))
                   .Apply((before, after) => (Start: before * outer.Start, End: after * outer.End)).As()
           select (moved, carried.Start, carried.End, outer.Writes.Add(write));

    private static ScalarScope Holding(ScalarScope scope, Bound by, double[] values)
        => scope with { Component = (bound, index) => ReferenceEquals(bound, by) ? values[index] : scope.Component(bound, index) };

    private static double Ruled(Motion motion, ScalarScope scope, Point3d start, ComponentRow row,
        double asked, (RhinoViewport Viewport, HeldKey Keys) active, (Seq<Graduation> Steps, bool Enabled) ruling) {
        Scale scale = row.Scale;
        double inside = scale.Nearest(asked).At;
        return active.Keys.HasFlag(HeldKey.Option) || inside != asked ? inside : Graduated();

        double Graduated() {
            bool coarse = active.Keys.HasFlag(HeldKey.Shift);
            Option<Point3d> startLocal = Returned(motion, scope).ToOption().Map(inverse => inverse * start);
            Point2d Project(double value)
                => (from local in startLocal
                    from trial in motion.Placed(Holding(scope, motion.By, [value])).ToOption()
                    select active.Viewport.WorldToClient(trial * local)).IfNone(Point2d.Unset);
            Point2d cursor = Project(inside);
            double dpi = active.Viewport.ParentView?.DisplayPipeline.DpiScale ?? 1f;
            double Distance(double value) => cursor.IsValid && Project(value) is { IsValid: true } projected ? cursor.DistanceTo(projected) / dpi : double.PositiveInfinity;
            Option<double> landmark = coarse ? None : Closest(scale.Landmarks.Map(mark => scale.Signed ? double.CopySign(mark.At, inside) : mark.At), 8d, Distance);
            return landmark.IfNone(() => ruling.Enabled || coarse
                ? ruling.Steps.Find(tick => {
                    double adjacent = scale.Nearest(inside + tick.Step).At == inside + tick.Step ? inside + tick.Step : inside - tick.Step;
                    double distance = Distance(adjacent);
                    return scale.Nearest(adjacent).At == adjacent && double.IsFinite(distance) && distance >= (coarse ? 56d : 12d);
                }).Map(tick => scale.Nearest(scale.Origin + tick.Step * double.Round((inside - scale.Origin) / tick.Step, MidpointRounding.AwayFromZero)).At).IfNone(inside)
                : inside);
        }
    }

    private static Fin<Transform> Returned(Motion motion, ScalarScope scope)
        => motion.Placed(scope).Bind(static placed => placed.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Declined, placed));
}

internal static class ScaleCurves {
    extension(ScaleCurve curve) {
        internal Scalar Warped(Scalar value)
            => value is Scalar.Constant constant ? curve.Warped(constant.Amount) : curve switch {
                ScaleCurve.Linear or ScaleCurve.Periodic => value,
                ScaleCurve.Log { Base: var radix } => value.Logarithm(radix),
                ScaleCurve.SymmetricLog { Threshold: var threshold } => (value < 0d).Choose(-1d, 1d) * (1d + value.Max(-value) / threshold).Logarithm(double.E),
                ScaleCurve.Power { Exponent: var exponent } => (value < 0d).Choose(-1d, 1d) * value.Max(-value).Power(exponent),
            };

        internal rhino_scale_curve Lowered
            => curve switch {
                ScaleCurve.Linear => new rhino_scale_curve { kind = rhino_scale_curve_kind.linear },
                ScaleCurve.Log { Base: var radix } => new rhino_scale_curve { kind = rhino_scale_curve_kind.logarithmic, parameter = radix },
                ScaleCurve.SymmetricLog { Threshold: var threshold } => new rhino_scale_curve { kind = rhino_scale_curve_kind.symmetric_logarithmic, parameter = threshold },
                ScaleCurve.Power { Exponent: var exponent } => new rhino_scale_curve { kind = rhino_scale_curve_kind.power, parameter = exponent },
                ScaleCurve.Periodic { Period: var period } => new rhino_scale_curve { kind = rhino_scale_curve_kind.periodic, parameter = period },
            };
    }
}

public sealed record SnapCurve(Rail Rail) {
    public CurveExtent Extent { get; init; } = CurveExtent.Segment;
    public CurveSnaps Snaps { get; init; } = CurveSnaps.Near;
    public InferenceKinds Inference { get; init; }

    internal Seq<Point3d> Candidates(ScalarScope scope, Point3d origin, Point3d near, Plane plane)
        => Rail.OnCurve<Seq<Point3d>>(scope, curve => curve.ClosestPoint(near, out double seed)
            ? Candidates(curve, origin, near, plane, seed).Strict()
            : Seq<Point3d>()).IfFail([]);

    private Seq<Point3d> Candidates(Curve curve, Point3d origin, Point3d near, Plane plane, double seed)
        => Seq(
                Conversions.Present(Snaps.HasFlag(CurveSnaps.Near), seed),
                Snaps.HasFlag(CurveSnaps.Tangent) && curve.GetLocalTangentPoint(origin, seed, out double tangent) ? Some(tangent) : None,
                Snaps.HasFlag(CurveSnaps.Perpendicular) && curve.GetLocalPerpPoint(origin, seed, out double normal) ? Some(normal) : None)
            .Somes().Filter(parameter => curve.Domain.IncludesParameter(parameter)).Map(curve.PointAt)
            + (Snaps.HasFlag(CurveSnaps.Quadrant) && curve.TryGetArc(out Arc arc) ? Quadrants(arc, plane) : [])
            + (Snaps.HasFlag(CurveSnaps.Near) && !curve.IsClosed && Extent != CurveExtent.Segment
                ? Extended(new Line(curve.PointAtEnd, curve.TangentAtEnd), near).ToSeq()
                    + (Extent == CurveExtent.Infinite ? Extended(new Line(curve.PointAtStart, -curve.TangentAtStart), near).ToSeq() : [])
                : []);

    private static Option<Point3d> Extended(Line ray, Point3d near)
        => ray.ClosestParameter(near) is > 0d and var travel ? Conversions.Present(ray.PointAt(travel)) : None;

    private static Seq<Point3d> Quadrants(Arc arc, Plane plane) {
        Transform project = Transform.PlanarProjection(arc.Plane);
        return Seq(plane.XAxis, -plane.XAxis, plane.YAxis, -plane.YAxis).Map(axis => project * axis)
            .Filter(static axis => axis.Length > Rhino.RhinoMath.ZeroTolerance)
            .Map(axis => arc.Center + arc.Radius / axis.Length * axis)
            .Filter(point => arc.ClosestPoint(point) is { IsValid: true } closest
                && point.DistanceTo(closest) <= Rhino.RhinoMath.ZeroTolerance * arc.Radius);
    }
}
