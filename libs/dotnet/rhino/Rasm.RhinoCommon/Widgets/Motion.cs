using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Styling;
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

    internal Seq<Vector3d> Along(Plane plane)
        => Seq((X.Mask, Axis: plane.XAxis), (Y.Mask, Axis: plane.YAxis), (Z.Mask, Axis: plane.ZAxis)).Filter(row => (Mask & row.Mask) is not 0u).Map(static row => row.Axis);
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
        => stations.Strict() switch {
            [var first, .., var last] samples when last.At - first.At is not 0d and var span && double.IsFinite(span)
                => Normalized(samples, first.At, span).Strict() switch {
                    var normalized when normalized.ForAll(static station => station.Point.IsValid)
                        && normalized.Zip(normalized.Tail).ForAll(static pair =>
                            pair.First.Point != pair.Second.Point && pair.Second.Share > pair.First.Share)
                        => new Rail(new RailShape.Stationed(normalized), first.At, last.At) { ByLength = false },
                    _ => None,
                },
            _ => None,
        };

    private static Seq<(double Share, Point3d Point)> Normalized(Seq<(double At, Point3d Point)> stations, double first, double span)
        => stations.Map(station => (Share: (station.At - first) / span, station.Point));

    private static PolylineCurve Stationed(Seq<(double Share, Point3d Point)> stations) {
        PolylineCurve curve = new(stations.Map(static station => station.Point));
        stations.ToIterable().Iter((station, index) => curve.SetParameter(index, station.Share));
        return curve;
    }

    // --- [PLACES]

    internal Fin<Curve> Shaped(ScalarScope scope)
        => Shape switch {
            RailShape.Geometry { Curve: { Disposed: false } curve } => curve,
            RailShape.Path { Value: var path } => PathCurve(path, scope),
            RailShape.Circular or RailShape.Stationed => Fixed(),
            RailShape.Geometry => Fault.Of(RhinoReason.Unavailable, Shape),
        };

    internal Curve Fixed() => _curve?.Value ?? throw new InvalidOperationException();

    private static Fin<Curve> PathCurve(Primitive.Path path, ScalarScope scope)
        => path.Through.Map(place => place.Value(scope)).Strict() switch {
            { Count: < 2 } points => Fault.Of(RhinoReason.Missing, points.Count),
            var points when path.Degree > 1 => Conversions.Required(Curve.CreateInterpolatedCurve(points, path.Degree), subject: path.Degree),
            var points => new PolylineCurve(points),
        };

    private (double From, double To) Warped(ScalarScope scope) => (Scaling.Warped(From.Value(scope)), Scaling.Warped(To.Value(scope)));

    internal Fin<double> Share(ScalarScope scope, double value)
        => Warped(scope) switch {
            var (from, to) when from == to && double.IsFinite(from) => 0d,
            var (from, to) when double.IsFinite(to - from) && double.IsFinite(Scaling.Warped(value) - from)
                => (Scaling.Warped(value) - from) / (to - from),
            var range => Fault.Of(RhinoReason.OutOfRange, (range, value)),
        };

    internal Fin<double> Valued(ScalarScope scope, double share)
        => Warped(scope) switch {
            var (from, to) when double.IsFinite(to - from) && double.IsFinite(share) => Scaling.Unwarped(double.Lerp(from, to, share)),
            var range => Fault.Of(RhinoReason.OutOfRange, (range, share)),
        };

    internal Fin<T> OnCurve<T>(ScalarScope scope, Func<Curve, Fin<T>> read)
        => Shaped(scope).Bind(curve => {
            using Curve? owned = Shape is RailShape.Path ? curve : null;
            return read(curve);
        });

    public Fin<Plane> At(double value, Option<ScalarScope> scope = default) {
        ScalarScope evaluated = scope.IfNone(ScalarScope.Still);
        return OnCurve(evaluated, curve => Located(evaluated, curve, value));
    }

    internal Fin<Plane> Located(ScalarScope scope, Curve curve, double value)
        => Share(scope, value).Map(share => {
            double parameter = Parameter(curve, curve.IsClosed ? share - double.Floor(share) : double.Clamp(share, 0d, 1d));
            Vector3d tangent = curve.TangentAt(parameter);
            Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent);
            return new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across);
        });

    private Fin<double> Closest(ScalarScope scope, Curve curve, Point3d to, double current)
        => from parameter in curve.ClosestPoint(to, out double found) ? Fin.Succ(found) : Fault.Of(RhinoReason.Declined, to)
           let fraction = ByLength && curve.GetLength() is > 0d and var whole
               ? parameter > curve.Domain.T0 ? curve.GetLength(new Interval(curve.Domain.T0, parameter)) / whole : 0d
               : curve.Domain.NormalizedParameterAt(parameter)
           from near in curve.IsClosed ? Share(scope, current) : fraction
           from value in Valued(scope, fraction + double.Round(near - fraction, MidpointRounding.ToEven))
           select value;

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
            RailShape.Path { Value: var path } => (path.Through.Head.IfNone(ScalarPoint.Origin), path.Through.Last.IfNone(ScalarPoint.Origin)),
            RailShape.Circular { Arc: var arc } => (arc.StartPoint, arc.EndPoint),
            RailShape.Stationed { Stations: var stations } => (stations[0].Point, stations[stations.Count - 1].Point),
        };

    private Func<Scalar, ScalarPoint> Polar(Arc arc) => at => ScalarPoint.Polar(arc.Plane, arc.Radius, arc.StartAngle + arc.Angle * Shared(at));

    private Scalar Shared(Scalar at) => (at - From) / (To - From);

    private double Parameter(Curve curve, double share) => ByLength && curve.NormalizedLengthParameter(share, out double parameter) ? parameter : curve.Domain.ParameterAt(share);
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

        internal Plane Pivot(ScalarScope scope) => new(Anchored(scope, Plane), Axes.Along(Plane).Head.IfNone(Plane.ZAxis));

        internal Option<Circle> Turning(ScalarScope scope, Point3d at) {
            Plane pivot = Pivot(scope);
            Vector3d offset = at - pivot.Origin;
            Vector3d reach = offset - offset * pivot.ZAxis * pivot.ZAxis;
            return reach.Length > Rhino.RhinoMath.ZeroTolerance
                ? Some(new Circle(new Plane(at - reach, reach, Vector3d.CrossProduct(pivot.ZAxis, reach)), reach.Length))
                : None;
        }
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
               let tangent = curve.TangentAt(parameter)
               select new Plane(curve.PointAt(parameter), tangent, Plane.ZAxis - Plane.ZAxis * tangent * tangent));
    }

    public Motion Times(Scalar factor)
        => factor is Scalar.Constant { Amount: 1d } ? this : this with {
            Spans = (Spans + By.Rows.Map(rows => rows.Skip(Spans.Count).Map(static row => (From: (Scalar)row.Range.T0, To: (Scalar)row.Range.T1))).IfFail([]))
                .Map(span => (From: factor * span.From, To: factor * span.To)).Strict(),
        };

    internal Plane Frame
        => this switch {
            Translate { Plane: var plane } => plane,
            Rotate { Plane: var plane } => plane,
            Scale { Plane: var plane } => plane,
            Along or Outward => Plane.WorldXY,
        };

    // --- [TRACKS]

    internal Scalar Mapped(ComponentRow row, Scalar value)
        => Spans.Head.Map(span => row.Range.Length switch {
            not 0d and > double.NegativeInfinity and < double.PositiveInfinity and var length => span.From + (span.To - span.From) * ((value - row.Range.T0) / length),
            _ => span.From,
        }).IfNone(value);

    internal Scalar Pace
        => (from span in Spans.Head
            from row in By.Rows.ToOption().Bind(static rows => rows.Head)
            let slope = (span.To - span.From) / row.Range.Length
            select slope.Max(-slope)).IfNone(1d);

    // --- [PLACEMENT]

    internal Seq<(Interval Range, double Value)> Held(ScalarScope scope, Seq<ComponentRow> rows) => rows.Map((row, index) => (row.Range, Value: scope.Component(By, index))).Strict();

    private Point3d Anchored(ScalarScope scope, Plane plane) => Origin.Map(origin => origin.Value(scope)).IfNone(plane.Origin);

    private double Mapped(ScalarScope scope, int index, Interval range, double value)
        => Spans.At(index).Map(span => range.Length switch {
            not 0d and > double.NegativeInfinity and < double.PositiveInfinity and var length => double.Lerp(span.From.Value(scope), span.To.Value(scope), (value - range.T0) / length),
            _ => span.From.Value(scope),
        }).IfNone(value);

    private double Unmapped(ScalarScope scope, int index, Interval range, double value)
        => Spans.At(index).Map(span => range.T0 + (value - span.From.Value(scope)) / Slope(scope, index, range)).IfNone(value);

    private double Slope(ScalarScope scope, int index, Interval range)
        => Spans.At(index).Map(span => (span.To.Value(scope) - span.From.Value(scope)) / range.Length).Filter(static slope => double.IsFinite(slope) && slope is not 0d).IfNone(1d);

    internal Fin<Transform> Placed(ScalarScope scope) => By.Rows.Bind(rows => Placed(scope, Held(scope, rows)));

    internal Fin<Transform> Placed(ScalarScope scope, Seq<(Interval Range, double Value)> held)
        => this switch {
            Translate { Plane: var plane, Axes: var axes } => Transform.Translation(axes.Along(plane)
                .Zip(held.Map((row, index) => Mapped(scope, index, row.Range, row.Value)))
                .Fold(Vector3d.Zero, static (offset, pair) => offset + pair.First * pair.Second)),
            Rotate turn => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                           let pivot = turn.Pivot(scope)
                           select Transform.Rotation(Mapped(scope, 0, row.Range, row.Value), pivot.ZAxis, pivot.Origin),
            Scale { Plane: var plane, Axes: var axes } => Scaled(plane with { Origin = Anchored(scope, plane) }, axes,
                held.Map((row, index) => Mapped(scope, index, row.Range, row.Value))),
            Along { Rail: var rail, FollowsTangent: true } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                                              from frame in rail.At(Mapped(scope, 0, row.Range, row.Value), scope)
                                                              select Transform.PlaneToPlane(Plane.WorldXY, frame),
            Along { Rail: var rail } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                        from frame in rail.At(Mapped(scope, 0, row.Range, row.Value), scope)
                                        select Transform.Translation(frame.Origin - Point3d.Origin),
            Outward { FollowsTangent: var follows } outward => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                                               from station in outward.Station(scope, None)
                                                               let raised = Transform.Translation(station.ZAxis * Mapped(scope, 0, row.Range, row.Value))
                                                               select follows ? raised * Transform.PlaneToPlane(Plane.WorldXY, station) : raised,
        };

    private static Transform Scaled(Plane plane, Axes axes, Seq<double> factors) => Transform.Scale(plane, Factor(axes, Axes.X, factors), Factor(axes, Axes.Y, factors), Factor(axes, Axes.Z, factors));

    private static double Factor(Axes axes, Axes axis, Seq<double> factors)
        => (axes.Mask & axis.Mask) switch {
            0u => 1d,
            _ => (factors.At(System.Numerics.BitOperations.PopCount(axes.Mask & (axis.Mask - 1u))) || factors.Last).IfNone(1d),
        };

    public Fin<Seq<double>> Moved(ScalarScope scope, Seq<(Interval Range, double Value)> held, Point3d start, Point3d end, bool snapped = false)
        => this switch {
            Translate { Plane: var plane, Axes: var axes } => axes.Along(plane)
                .Zip(held)
                .Map((pair, index) => pair.Second.Value + (end - start) * pair.First / Slope(scope, index, pair.Second.Range)),
            Rotate turn => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                           let pivot = turn.Pivot(scope)
                           let angle = Vector3d.VectorAngle(start - pivot.Origin, end - pivot.Origin, pivot)
                           from turned in Fault.Unless(Rhino.RhinoMath.IsValidDouble(angle), RhinoReason.Declined, (start, end, pivot))
                           select Seq(row.Value + double.Ieee754Remainder(angle, double.Tau) / Slope(scope, 0, row.Range)),
            Scale { Plane: var plane, Axes: var axes } => Scaled(scope, plane, axes, held, start, end),
            Along { Rail: var rail } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                        let current = Mapped(scope, 0, row.Range, row.Value)
                                        from value in rail.Moved(scope, current, start, end, snapped)
                                        select Unmapped(scope, 0, row.Range, value).Cons(held.Tail.Map(static rest => rest.Value)),
            Outward outward => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                               from station in outward.Station(scope, Some(start))
                               select Seq(row.Value + (end - start) * station.ZAxis / Slope(scope, 0, row.Range)),
        };

    private Seq<double> Scaled(ScalarScope scope, Plane plane, Axes axes, Seq<(Interval Range, double Value)> held, Point3d start, Point3d end) {
        Point3d origin = Anchored(scope, plane);
        Vector3d from = start - origin;
        Vector3d to = end - origin;
        return held switch {
            [var single] => axes.Along(plane).Fold(Vector3d.Zero, (sum, axis) => sum + from * axis * axis) switch {
                var radial when radial.Length > Rhino.RhinoMath.ZeroTolerance
                    => Seq(Unmapped(scope, 0, single.Range, Mapped(scope, 0, single.Range, single.Value) * (to * radial / radial.SquareLength))),
                _ => Seq(single.Value),
            },
            _ => axes.Along(plane).Zip(held).Map((pair, index) => (from * pair.First) switch {
                var travel when double.Abs(travel) > Rhino.RhinoMath.ZeroTolerance
                    => Unmapped(scope, index, pair.Second.Range, Mapped(scope, index, pair.Second.Range, pair.Second.Value) * (to * pair.First / travel)),
                _ => pair.Second.Value,
            }),
        };
    }

    public Option<GuideConstraint> Path(ScalarScope scope, Point3d at)
        => this switch {
            Translate { Plane: var plane, Axes: var axes } => Spanned(at, axes.Along(plane)),
            Rotate turn when uint.IsPow2(turn.Axes.Mask) => turn.Turning(scope, at)
                .Map<GuideConstraint>(static circle => new GuideConstraint.OnCircle(circle))
                .IfNone(() => new GuideConstraint.OnPlane(turn.Pivot(scope))),
            Rotate => None,
            Scale { Plane: var plane, Axes: var axes } when !uint.IsPow2(axes.Mask) && BoundComponents.For(By).ToOption().Exists(static codec => codec.Count is 1)
                => Anchored(scope, plane) switch {
                    var origin when at.DistanceTo(origin) > Rhino.RhinoMath.ZeroTolerance => new GuideConstraint.OnLine(new Line(origin, at)),
                    _ => None,
                },
            Scale { Plane: var plane, Axes: var axes } => Spanned(Anchored(scope, plane), axes.Along(plane)),
            Along { Rail: var rail } => rail.Shaped(scope).ToOption().Map<GuideConstraint>(static curve => new GuideConstraint.OnGeometry(curve)),
            Outward outward => outward.Station(scope, Some(at)).ToOption().Map<GuideConstraint>(station => new GuideConstraint.OnLine(new Line(at, station.ZAxis))),
        };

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

    internal Option<GuideConstraint> Path(ScalarScope scope, Point3d at)
        => Motions switch {
            [var motion] => motion.Path(scope, at),
            [var first, ..] => Motions.Tail.Fold(Freedom(first.Path(scope, at), at), (held, motion) =>
                from left in held
                from right in Freedom(motion.Path(scope, at), at)
                from combined in (left, right) switch {
                    (GuideConstraint.OnLine { Line: var a }, GuideConstraint.OnLine { Line: var b }) when a.Direction.IsParallelTo(b.Direction) is not 0
                        => Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(at, a.Direction))),
                    (GuideConstraint.OnLine { Line: var a }, GuideConstraint.OnLine { Line: var b })
                        => new GuideConstraint.OnPlane(new Plane(at, a.Direction, b.Direction)),
                    (GuideConstraint.OnPlane { Plane: var plane }, GuideConstraint.OnLine { Line: var line })
                        when line.Direction.IsPerpendicularTo(plane.ZAxis) => new GuideConstraint.OnPlane(plane with { Origin = at }),
                    (GuideConstraint.OnLine { Line: var line }, GuideConstraint.OnPlane { Plane: var plane })
                        when line.Direction.IsPerpendicularTo(plane.ZAxis) => new GuideConstraint.OnPlane(plane with { Origin = at }),
                    (GuideConstraint.OnPlane { Plane: var a }, GuideConstraint.OnPlane { Plane: var b })
                        when a.ZAxis.IsParallelTo(b.ZAxis) is not 0 => new GuideConstraint.OnPlane(a with { Origin = at }),
                    _ => None,
                }
                select combined),
            _ => None,
        };

    private static Option<GuideConstraint> Freedom(Option<GuideConstraint> constraint, Point3d at)
        => constraint.Bind(held => held switch {
            GuideConstraint.OnLine { Line: var line } when line.Length > Rhino.RhinoMath.ZeroTolerance
                => Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(at, line.Direction))),
            GuideConstraint.OnPlane { Plane: var plane } when plane.IsValid => new GuideConstraint.OnPlane(plane with { Origin = at }),
            GuideConstraint.OnCircle { Circle: var circle } when circle.IsValid => new GuideConstraint.OnPlane(circle.Plane with { Origin = at }),
            GuideConstraint.OnArc { Arc: var arc } when arc.IsValid => new GuideConstraint.OnPlane(arc.Plane with { Origin = at }),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.TryGetPlane(out Plane flat) && flat.IsValid
                => new GuideConstraint.OnPlane(flat with { Origin = at }),
            GuideConstraint.OnLine or GuideConstraint.OnPlane or GuideConstraint.OnCircle or GuideConstraint.OnArc or GuideConstraint.OnGeometry
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane
                or GuideConstraint.OnVirtualPlane => None,
        });

    // --- [WRITES]

    internal (PointRequest Request, Func<PointPick, IO<Unit>> Commit) Requested(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme) {
        Option<GuideConstraint> path = Guide.Constraint || Path(scope, anchor);
        Option<Rhino.Display.RhinoView> view = Optional(doc.Views.ActiveView);
        Option<Vector3d> along = path.Bind(constraint => constraint switch {
            GuideConstraint.OnLine line => Some(line.Line.UnitTangent),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.ClosestPoint(anchor, out double at) => Some(curve.TangentAt(at)),
            GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnPlane or GuideConstraint.OnSphere or GuideConstraint.OnCylinder
                or GuideConstraint.OnGeometry or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        });
        Option<DraftingAids> aids = GridSnap ? view.Map(static active => DraftingAids.Current(active.ActiveViewport)) : None;
        Option<Func<Point3d, Point3d>> grid = aids.Bind(held => path.Bind(constraint => constraint switch {
            GuideConstraint.OnPlane { Plane: var plane } => held.Lattice(plane).Map<Func<Point3d, Point3d>>(lattice => point => {
                Vector3d offset = point - lattice.Plane.Origin;
                double x = offset * lattice.Plane.XAxis;
                double y = offset * lattice.Plane.YAxis;
                return point + (Rounded(x / lattice.Spacing) * lattice.Spacing - x) * lattice.Plane.XAxis
                    + (Rounded(y / lattice.Spacing) * lattice.Spacing - y) * lattice.Plane.YAxis;
            }),
            GuideConstraint.OnLine or GuideConstraint.OnGeometry { Geometry: Curve } when Motions is [Motion.Translate or Motion.Along]
                && (constraint is not GuideConstraint.OnGeometry { Geometry: Curve curve } || curve.IsLinear())
                => along.Bind(held.Lattice).Map<Func<Point3d, Point3d>>(line => point => {
                    double projected = line.ClosestParameter(point);
                    return point + (Rounded(projected) - projected) * line.Direction;
                }),
            GuideConstraint.OnLine or GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnSphere or GuideConstraint.OnCylinder
                or GuideConstraint.OnGeometry or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        }));
        static double Rounded(double value) => double.Round(value, MidpointRounding.AwayFromZero);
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
                  from candidate in ClosestSnap(scope, Base.Map(place => place.Value(scope)).IfNone(anchor), point, port, client)
                  select candidate;
            bool snapped = exact || guided.IsSome;
            bool gridded = !snapped && !keys.HasFlag(HeldKey.Option) && grid.IsSome;
            Option<(Rhino.Display.RhinoViewport Viewport, HeldKey Keys)> ruler = Ruling.IsSome && !snapped && !gridded
                ? view.Map(active => (active.ActiveViewport, keys)) : None;
            return together(snapped ? Moved(scope, anchor, guided.IfNone(point), phase, snapped: true)
                : lanes.Bind(scrub => window.Map(at => scrub(at, phase))).IfNone(() => Moved(scope, anchor,
                    gridded ? grid.Map(project => project(point)).IfNone(point) : point, phase, snapped: gridded, ruling: ruler)));
        }

        return (new PointRequest {
            Guide = Guide with { Constraint = path },
            Base = Some(Base.Map(place => place.Value(scope)).IfNone(anchor)),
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
        return SnapCurves.Bind(curve => curve.Candidates(scope, origin, point, plane))
            .Choose(candidate => port.WorldToClient(candidate) is { IsValid: true } projected
                ? Some((Point: candidate, Distance: projected.DistanceToSquared(cursor))) : None)
            .Filter(hit => hit.Distance <= radius * radius)
            .Fold(Option<(Point3d Point, double Distance)>.None, static (best, next) =>
                best.Exists(hit => hit.Distance <= next.Distance) ? best : Some(next))
            .Map(static hit => hit.Point);
    }

    internal IO<Unit> Moved(ScalarScope scope, Point3d start, Point3d end, EditPhase phase, bool snapped = false,
        Option<(Rhino.Display.RhinoViewport Viewport, HeldKey Keys)> ruling = default)
        => IO.lift(Motions.Map(static (motion, index) => (Motion: motion, Index: index))
                .FoldM((Scope: scope, Start: start, End: end, Writes: Seq<IO<Unit>>()), (outer, step) => Carried(outer, step, phase, snapped, ruling)).As())
            .Bind(static outer => outer.Writes.MapM(static write => write))
            .Map(static _ => unit);

    private Fin<(ScalarScope Scope, Point3d Start, Point3d End, Seq<IO<Unit>> Writes)> Carried(
        (ScalarScope Scope, Point3d Start, Point3d End, Seq<IO<Unit>> Writes) outer, (Motion Motion, int Index) step, EditPhase phase, bool snapped,
        Option<(Rhino.Display.RhinoViewport Viewport, HeldKey Keys)> ruling)
        => from codec in BoundComponents.For(step.Motion.By)
           from rows in codec.Rows(step.Motion.By)
           let held = step.Motion.Held(outer.Scope, rows)
           from asked in step.Motion.Moved(outer.Scope, held, outer.Start, outer.End, snapped)
           let values = asked.Map((value, index) => rows.At(index).Map(row =>
               (step.Index == Motions.Count - 1 && rows.Count is 1 ? ruling.Bind(active => Ruling.Map(rule =>
                    Ruled(step.Motion, outer.Scope, outer.Start, row, held, value, active, rule))) : None)
               .IfNone(() => row.Scale.Nearest(value).At)).IfNone(value)).ToArray()
           from write in codec.Written(step.Motion.By, values, phase)
           let moved = outer.Scope with { Component = (bound, index) => ReferenceEquals(bound, step.Motion.By) ? values[index] : outer.Scope.Component(bound, index) }
           from carried in step.Index == Motions.Count - 1
               ? (outer.Start, outer.End)
               : (Returned(step.Motion, outer.Scope, held), Returned(step.Motion, moved, step.Motion.Held(moved, rows)))
                   .Apply((before, after) => (Start: before * outer.Start, End: after * outer.End)).As()
           select (moved, carried.Start, carried.End, outer.Writes.Add(write));

    private static double Ruled(Motion motion, ScalarScope scope, Point3d start, ComponentRow row, Seq<(Interval Range, double Value)> held,
        double asked, (Rhino.Display.RhinoViewport Viewport, HeldKey Keys) active, (Seq<Graduation> Steps, bool Enabled) ruling) {
        Scale scale = row.Scale;
        double inside = scale.Nearest(asked).At;
        return active.Keys.HasFlag(HeldKey.Option) || inside != asked ? inside : Graduated();

        double Graduated() {
            bool coarse = active.Keys.HasFlag(HeldKey.Shift);
            Option<Point3d> startLocal = motion.Placed(scope, held).ToOption()
                .Bind<Point3d>(original => original.TryGetInverse(out Transform inverse) ? Some(inverse * start) : None);
            Point2d Project(double value)
                => (from local in startLocal
                    from trial in motion.Placed(scope, [(held[0].Range, value)]).ToOption()
                    select active.Viewport.WorldToClient(trial * local)).IfNone(Point2d.Unset);
            Point2d cursor = Project(inside);
            double dpi = active.Viewport.ParentView?.DisplayPipeline.DpiScale ?? 1f;
            double Distance(double value) => cursor.IsValid && Project(value) is { IsValid: true } projected ? cursor.DistanceTo(projected) / dpi : double.PositiveInfinity;
            Option<double> landmark = coarse ? None : scale.Landmarks
                .Map(mark => scale.Signed ? double.CopySign(mark.At, inside) : mark.At)
                .Map(value => (Value: value, Search: Distance(value))).Filter(static mark => mark.Search <= 8d)
                .Fold(Option<(double Value, double Search)>.None, static (best, next) =>
                    best.Exists(mark => mark.Search <= next.Search) ? best : Some(next)).Map(static mark => mark.Value);
            return landmark.IfNone(() => ruling.Enabled || coarse
                ? ruling.Steps.Find(tick => {
                    double adjacent = scale.Nearest(inside + tick.Step).At == inside + tick.Step ? inside + tick.Step : inside - tick.Step;
                    double distance = Distance(adjacent);
                    return scale.Nearest(adjacent).At == adjacent && double.IsFinite(distance) && distance >= (coarse ? 56d : 12d);
                }).Map(tick => scale.Nearest(scale.Origin + tick.Step * double.Round((inside - scale.Origin) / tick.Step, MidpointRounding.AwayFromZero)).At).IfNone(inside)
                : inside);
        }
    }

    private static Fin<Transform> Returned(Motion motion, ScalarScope scope, Seq<(Interval Range, double Value)> held)
        => motion.Placed(scope, held).Bind(static placed => placed.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Declined, placed));
}

internal static class ScaleCurves {
    extension(ScaleCurve curve) {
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
                ? Extended(curve.PointAtEnd, curve.TangentAtEnd, near).ToSeq()
                    + (Extent == CurveExtent.Infinite ? Extended(curve.PointAtStart, -curve.TangentAtStart, near).ToSeq() : [])
                : []);

    private static Option<Point3d> Extended(Point3d end, Vector3d tangent, Point3d near)
        => (near - end) * tangent is > 0d and var travel ? Conversions.Present(end + tangent * travel) : None;

    private static Seq<Point3d> Quadrants(Arc arc, Plane plane)
        => Seq(plane.XAxis, -plane.XAxis, plane.YAxis, -plane.YAxis)
            .Map(axis => axis - axis * arc.Plane.ZAxis * arc.Plane.ZAxis)
            .Filter(static axis => axis.Length > Rhino.RhinoMath.ZeroTolerance)
            .Map(axis => arc.Center + arc.Radius / axis.Length * axis)
            .Filter(point => point.DistanceTo(arc.PointAt(arc.ClosestParameter(point))) <= Rhino.RhinoMath.ZeroTolerance * arc.Radius);
}
