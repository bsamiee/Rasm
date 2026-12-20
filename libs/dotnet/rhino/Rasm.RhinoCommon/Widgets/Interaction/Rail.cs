using Rasm.RhinoCommon.Widgets.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.RhinoCommon.Widgets.Interaction;

[Flags]
public enum CurveSnaps {
    None = (int)rhino_snap_curve_flags.none,
    Near = (int)rhino_snap_curve_flags.near,
    Tangent = (int)rhino_snap_curve_flags.tangent,
    Perpendicular = (int)rhino_snap_curve_flags.perpendicular,
    Quadrant = (int)rhino_snap_curve_flags.quadrant,
    Drawn = (int)rhino_snap_curve_flags.drawn,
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

    private static readonly ConditionalWeakTable<RailShape, Lazy<Curve>> s_curves = [];

    public Rail(Curve curve, Scalar from, Scalar to) : this(new RailShape.Geometry(curve), from, to) { }

    public Rail(Primitive.Path path, Scalar from, Scalar to) : this(new RailShape.Path(path), from, to) { }

    private Rail(RailShape shape, Scalar from, Scalar to) => (Shape, From, To) = (shape, from, to);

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

    private Curve Fixed() => s_curves.GetValue(Shape, static shape => new Lazy<Curve>(() => Built(shape))).Value;

    internal Curve Built() => Built(Shape);

    private static Curve Built(RailShape shape) => shape switch {
        RailShape.Circular { Arc: var arc } => new ArcCurve(arc),
        RailShape.Stationed { Stations: var stations } => Stationed(stations),
        RailShape.Geometry or RailShape.Path => throw new InvalidOperationException(),
    };

    private Interval Warped(ScalarScope scope) => new(Scaling.Warped(From.Value(scope)), Scaling.Warped(To.Value(scope)));

    private Fin<double> Share(Interval range, double value)
        => range.Length is 0d ? 0d : Scaling.Warped(value) switch {
            var at when double.IsFinite(range.Length) && double.IsFinite(at - range.T0) => range.NormalizedParameterAt(at),
            _ => Fault.Of(RhinoReason.OutOfRange, (range, value)),
        };

    internal Fin<T> OnCurve<T>(ScalarScope scope, Func<Curve, Fin<T>> read) {
        using Curve? curve = Shape is RailShape.Path { Value: var path } ? Traced(path, scope) : null;
        return Shape is RailShape.Path drawn
            ? Optional(curve).ToFin(Fault.Of(RhinoReason.Missing, drawn.Value)).Bind(read)
            : Shaped().Bind(read);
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
        => from share in Share(Warped(scope), value)
           let at = curve.IsClosed ? share - double.Floor(share) : double.Clamp(share, 0d, 1d)
           from parameter in ByLength
               ? (curve.NormalizedLengthParameter(at, out double along) ? Fin.Succ(along) : Fault.Of(RhinoReason.Declined, at))
               : curve.Domain.ParameterAt(at)
           let tangent = curve.TangentAt(parameter)
           let across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent)
           select new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across);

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
            RailShape.Path { Value: { Closed: false, Through: [var from, var to] } }
                => Some<Func<Scalar, ScalarPoint>>(at => from.Toward(to, Shared(at))),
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
