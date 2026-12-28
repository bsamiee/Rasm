using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;

namespace Rasm.RhinoCommon.Widgets.Interaction;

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

[SmartEnum]
public sealed partial class CurveExtent {
    public static readonly CurveExtent Segment = new(rhino_snap_curve_extent.segment);
    public static readonly CurveExtent Infinite = new(rhino_snap_curve_extent.infinite);
    public static readonly CurveExtent Ray = new(rhino_snap_curve_extent.ray);

    internal rhino_snap_curve_extent Lowered { get; }
}

public closed record TrackShape {
    public sealed record Geometry(Curve Curve) : TrackShape;
    public sealed record Path(Primitive.Path Value) : TrackShape;
    public sealed record Circular(Arc Arc) : TrackShape;
    public sealed record Stationed : TrackShape {
        public Seq<(double Share, Point3d Point)> Stations { get; }

        internal Stationed(Seq<(double Share, Point3d Point)> stations) => Stations = stations;
    }
}

public sealed record TrackMapping(ScaleCurve Curve, Interval Domain, Scalar From, Scalar To) {
    private Interval Span => new(Curve.Warped(Domain.T0), Curve.Warped(Domain.T1));

    internal bool Variable => Span.IsValid && double.IsNormal(Span.Length) && (From, To) switch {
        (Scalar.Constant { Amount: var first }, Scalar.Constant { Amount: var second })
            => new Interval(first, second) is { IsValid: true, Length: var length } && double.IsNormal(length),
        (Scalar.Constant { Amount: var first }, _) => Rhino.RhinoMath.IsValidDouble(first),
        (_, Scalar.Constant { Amount: var second }) => Rhino.RhinoMath.IsValidDouble(second),
        _ => From != To,
    };

    internal Scalar Forward(Scalar value) => Span.IsValid && double.IsNormal(Span.Length)
        ? From + (To - From) * ((Curve.Warped(value) - Span.T0) / Span.Length) : From;

    internal Scalar Reverse(Scalar station)
        => !Variable ? double.NaN
            : station == From ? Domain.T0
            : station == To ? Domain.T1
            : Curve.Unwarped(Span.T0 + Span.Length * ((station - From) / (To - From)));

    internal double Forward(ScalarScope scope, double value) => Mapped(scope, value, requireSpan: false).IfNone(double.NaN);

    internal Option<double> Mapped(ScalarScope scope, double value, bool requireSpan = true)
        => (Span, new Interval(From.Value(scope), To.Value(scope))) switch {
            ( { IsValid: true, Length: var spanLength } span, { IsValid: true, Length: var outputLength } output)
                when double.IsNormal(spanLength) && (!requireSpan || double.IsNormal(outputLength))
                && Rhino.RhinoMath.IsValidDouble(value)
                && span.NormalizedParameterAt(Curve.Warped(value)) is var fraction && Rhino.RhinoMath.IsValidDouble(fraction)
                => Conversions.Present(output.ParameterAt(fraction)),
            (var span, { IsValid: true } output) when !requireSpan && !(span.IsValid && double.IsNormal(span.Length))
                => Conversions.Present(output.T0),
            _ => None,
        };

    internal double Reverse(ScalarScope scope, double station)
        => (Span, new Interval(From.Value(scope), To.Value(scope))) switch {
            ( { IsValid: true, Length: var spanLength } span, { IsValid: true, Length: var outputLength } output)
                when double.IsNormal(spanLength) && double.IsNormal(outputLength) && Rhino.RhinoMath.IsValidDouble(station)
                => Curve.Unwarped(span.ParameterAt(output.NormalizedParameterAt(station))),
            _ => double.NaN,
        };
}

public sealed record Track {
    public TrackShape Shape { get; private init; }
    public Scalar From { get; init; }
    public Scalar To { get; init; }
    public ScaleCurve Scaling { get; init; } = new ScaleCurve.Linear();
    public bool ByLength { get; init; } = true;
    public Seq<TrackMapping> Mappings { get; private init; }
    private Option<double> CapturedLength { get; init; }

    private static readonly ConditionalWeakTable<TrackShape, Lazy<Curve>> s_curves = [];

    public Track(Curve curve, Scalar from, Scalar to) : this(new TrackShape.Geometry(curve), from, to) { }

    public Track(Primitive.Path path, Scalar from, Scalar to) : this(new TrackShape.Path(path), from, to) { }

    private Track(TrackShape shape, Scalar from, Scalar to) => (Shape, From, To) = (shape, from, to);

    public static Track Around(Circle circle) => Along(new Arc(circle, double.Tau));

    public static Track Along(Arc arc) => new(new TrackShape.Circular(arc), 0d, arc.Angle);

    public Track Calibrated(params Seq<TrackMapping> mappings) => mappings.IsEmpty ? this : this with { Mappings = (mappings + Mappings).Strict() };

    internal (Scalar From, Scalar To) Domain => (Source(From), Source(To));

    private Scalar Source(Scalar station) => Mappings.Rev().Fold(station, static (value, mapping) => mapping.Reverse(value));

    public static Option<Track> Through(Seq<(double At, Point3d Point)> stations)
        => from first in stations.Head
           from last in stations.Last
           let range = new Interval(first.At, last.At)
           where range.IsValid && double.IsNormal(range.Length)
               && stations.ForAll(static station => Rhino.RhinoMath.IsValidDouble(station.At) && station.Point.IsValid)
           let samples = stations.Map(station => (Share: range.NormalizedParameterAt(station.At), station.Point)).Strict()
           where samples.Zip(samples.Tail).ForAll(static pair => pair.First.Point != pair.Second.Point && pair.Second.Share > pair.First.Share)
           select new Track(new TrackShape.Stationed(samples), first.At, last.At) { ByLength = false };

    private static PolylineCurve Stationed(Seq<(double Share, Point3d Point)> stations) {
        PolylineCurve curve = new(stations.Map(static station => station.Point));
        stations.ToIterable().Iter((station, index) => curve.SetParameter(index, station.Share));
        return curve;
    }

    // --- [CURVES]

    private Fin<Curve> Shaped()
        => Shape switch {
            TrackShape.Geometry { Curve: { Disposed: false } curve } => curve,
            TrackShape.Circular or TrackShape.Stationed => s_curves.GetValue(Shape, static shape => new Lazy<Curve>(() => Built(shape))).Value,
            TrackShape.Geometry or TrackShape.Path => Fault.Of(RhinoReason.Unavailable, Shape),
        };

    internal Curve Built() => Built(Shape);

    private static Curve Built(TrackShape shape) => shape switch {
        TrackShape.Circular { Arc: var arc } => new ArcCurve(arc),
        TrackShape.Stationed { Stations: var stations } => Stationed(stations),
        TrackShape.Geometry or TrackShape.Path => throw new InvalidOperationException(),
    };

    internal Fin<T> OnCurve<T>(ScalarScope scope, Func<Curve, Fin<T>> read) {
        using Curve? curve = Shape is TrackShape.Path { Value: var path } ? Traced(path, scope) : null;
        return Shape is TrackShape.Path drawn
            ? Optional(curve).ToFin(Fault.Of(RhinoReason.Missing, drawn.Value)).Bind(read)
            : Shaped().Bind(read);
    }

    private static Curve? Traced(Primitive.Path path, ScalarScope scope) => path.CurveThrough(path.Through.Map(place => place.Value(scope)).Strict());

    internal IO<Track> Captured(ScalarScope scope)
        => from shape in Shape switch {
            TrackShape.Geometry => Owned(IO.lift(() => Shaped().Map(static curve => curve.DuplicateCurve()))),
            TrackShape.Path { Value: var path } => Owned(IO.lift(() => Conversions.Required(Traced(path, scope), subject: path))),
            TrackShape.Circular or TrackShape.Stationed => IO.pure(Shape),
        }
           let track = this with {
               Shape = shape,
               From = From.Value(scope),
               To = To.Value(scope),
               Mappings = Mappings.Map(mapping => mapping with { From = mapping.From.Value(scope), To = mapping.To.Value(scope) }).Strict(),
           }
           select ByLength ? track with { CapturedLength = track.Shaped().ToOption().Bind(Length) } : track;

    private static IO<TrackShape> Owned(IO<Curve> curve) => Scopes.Acquired(curve).Map<TrackShape>(static held => new TrackShape.Geometry(held));

    internal IO<Option<GuideConstraint>> Constraint(ScalarScope scope, double value, Point3d grabbed)
        => from track in Shape is TrackShape.Path ? Captured(scope) : IO.pure(this)
           from curve in IO.lift(track.Shaped)
           from station in IO.lift(() => track.Located(scope, curve, value))
           let offset = grabbed - station.Origin
           from trace in offset.IsZero ? IO.pure(curve) :
               Scopes.Acquired(IO.lift(curve.DuplicateCurve)).Bind(held =>
                   Calls.Accepted(() => held.Translate(offset)).Map(_ => held))
           select Some<GuideConstraint>(new GuideConstraint.OnGeometry(trace));

    // --- [STATIONS]

    private Interval Warped(ScalarScope scope) => new(Scaling.Warped(From.Value(scope)), Scaling.Warped(To.Value(scope)));

    private Fin<double> Share(ScalarScope scope, Interval range, double value)
        => Mappings.Fold(Conversions.Present(value), (station, mapping) => station.Bind(at => mapping.Mapped(scope, at)))
            .Bind(station => Conversions.Present(Scaling.Warped(station)))
            .Bind(at => range.IsValid && double.IsFinite(range.Length)
                ? Conversions.Present(range.Length is 0d ? 0d : range.NormalizedParameterAt(at))
                : None)
            .ToFin(Fault.Of(RhinoReason.OutOfRange, (range, value)));

    public Fin<Plane> At(double value, Option<ScalarScope> scope = default) {
        ScalarScope evaluated = scope.IfNone(ScalarScope.Still);
        return OnCurve(evaluated, curve => Located(evaluated, curve, value));
    }

    public Fin<Seq<Plane>> At(Seq<double> values, Option<ScalarScope> scope = default) {
        ScalarScope evaluated = scope.IfNone(ScalarScope.Still);
        return values.IsEmpty ? Seq<Plane>() : OnCurve(evaluated, curve => Located(evaluated, curve, values));
    }

    internal Fin<Plane> Located(ScalarScope scope, Curve curve, double value)
        => Parameter(scope, curve, Warped(scope), value).Bind(parameter => Frame(curve, parameter));

    private Fin<Seq<Plane>> Located(ScalarScope scope, Curve curve, Seq<double> values) {
        Interval range = Warped(scope);
        bool closed = curve.IsClosed;
        return from shares in values.TraverseM(value => Share(scope, range, value).Map(share => Bounded(share, closed))).As()
               from parameters in ByLength ? Measured(curve, shares) : shares.Map(curve.Domain.ParameterAt).Strict()
               from frames in parameters.TraverseM(parameter => Frame(curve, parameter)).As()
               select frames;
    }

    private static Fin<Seq<double>> Measured(Curve curve, Seq<double> shares) {
        double[] ordered = [.. shares.Distinct().Order()];
        return Optional(curve.NormalizedLengthParameters(ordered, absoluteTolerance: 0d))
            .Filter(found => found.Length == ordered.Length)
            .ToFin(Fault.Of(RhinoReason.Declined, shares))
            .Bind(parameters => shares.TraverseM(share => Mapped(parameters, share)).As());

        Fin<double> Mapped(double[] parameters, double share)
            => System.Array.BinarySearch(ordered, share) is >= 0 and var index
                ? parameters[index] : Fault.Of(RhinoReason.Declined, share);
    }

    private Fin<double> Parameter(ScalarScope scope, Curve curve, Interval range, double value)
        => Share(scope, range, value).Bind<double>(share => Bounded(share, curve.IsClosed) switch {
            > 0d and < 1d and var bounded when ByLength => curve.NormalizedLengthParameter(bounded, out double result)
                ? result : Fault.Of(RhinoReason.Declined, bounded),
            var bounded => curve.Domain.ParameterAt(bounded),
        });

    private static double Bounded(double share, bool closed) => closed ? share - double.Floor(share) : double.Clamp(share, 0d, 1d);

    private static Fin<Plane> Frame(Curve curve, double parameter) {
        Vector3d tangent = curve.TangentAt(parameter);
        Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent);
        return Conversions.Present(new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across))
            .ToFin(Fault.Of(RhinoReason.Declined, parameter));
    }

    internal Option<Func<Scalar, ScalarPoint>> Place
        => Shape switch {
            TrackShape.Circular { Arc: var arc } => Polar(arc),
            TrackShape.Geometry { Curve: { Disposed: false } curve } when ByLength && curve.TryGetArc(out Arc arc) => Polar(arc),
            TrackShape.Geometry { Curve: { Disposed: false } curve } when ByLength && curve.IsLinear()
                => Some<Func<Scalar, ScalarPoint>>(at => ((ScalarPoint)curve.PointAtStart).Toward(curve.PointAtEnd, Shared(at, closed: false))),
            TrackShape.Path { Value: { Closed: false, Through: [var from, var to] } }
                => Some<Func<Scalar, ScalarPoint>>(at => from.Toward(to, Shared(at, closed: false))),
            TrackShape.Stationed { Stations: [var from, var to] }
                => Some<Func<Scalar, ScalarPoint>>(at => ((ScalarPoint)from.Point).Toward(to.Point, Shared(at, closed: false))),
            TrackShape.Geometry or TrackShape.Path or TrackShape.Stationed => None,
        };

    internal (ScalarPoint Start, ScalarPoint End) Ends
        => Shape switch {
            TrackShape.Geometry { Curve: { Disposed: false } curve } => (curve.PointAtStart, curve.PointAtEnd),
            TrackShape.Geometry => (ScalarPoint.Origin, ScalarPoint.Origin),
            TrackShape.Path { Value: var path } => (path.Through.Head.IfNone(ScalarPoint.Origin), (path.Closed ? path.Through.Head : path.Through.Last).IfNone(ScalarPoint.Origin)),
            TrackShape.Circular { Arc: var arc } => (arc.StartPoint, arc.EndPoint),
            TrackShape.Stationed { Stations: var stations } => (stations[0].Point, stations[^1].Point),
        };

    private Func<Scalar, ScalarPoint> Polar(Arc arc) => at => ScalarPoint.Polar(arc.Plane, arc.Radius, arc.StartAngle + arc.Angle * Shared(at, arc.IsCircle));

    private Scalar Shared(Scalar at, bool closed) {
        Scalar start = Scaling.Warped(From);
        Scalar length = Scaling.Warped(To) - start;
        Scalar moving = (length > 0d) + (length < 0d);
        Scalar station = Mappings.Fold(at, static (value, mapping) => mapping.Forward(value));
        Scalar share = moving * (Scaling.Warped(station) - start) / (length + (1d - moving));
        return closed ? share : share.Max(0d).Min(1d);
    }

    // --- [PROJECTION]

    public Fin<(double Value, Plane Frame)> Project(Point3d point, Option<double> near = default, Option<ScalarScope> scope = default, bool local = true) {
        ScalarScope evaluated = scope.IfNone(ScalarScope.Still);
        return OnCurve(evaluated, curve =>
            from reached in Reached(evaluated, curve, Warped(evaluated), point, near, local)
            from frame in Frame(curve, reached.Parameter)
            select (reached.Value, Frame: frame));
    }

    private Fin<(double Value, double Parameter)> Reached(ScalarScope scope, Curve curve, Interval range, Point3d point, Option<double> near, bool local)
        => from parameter in Nearest(scope, curve, range, point, local ? near : None)
           from value in MeasuredValue(scope, curve, range, parameter, near)
           select (value, parameter);

    private Fin<double> Nearest(ScalarScope scope, Curve curve, Interval range, Point3d point, Option<double> near) {
        return Conversions.Present(point).ToFin(Fault.Of(RhinoReason.Invalid, point)).Bind(valid => near.Match(
            Some: value => Parameter(scope, curve, range, value).Bind<double>(seed => curve.LocalClosestPoint(valid, seed, out double found)
                ? Across(valid, found) : Fault.Of(RhinoReason.Declined, (point, seed))),
            None: () => curve.ClosestPoint(valid, out double found) ? found : Fault.Of(RhinoReason.Declined, point)));

        double Across(Point3d valid, double found) {
            Interval domain = curve.Domain;
            Option<double> opposite = curve.IsClosed switch {
                true when Scalar.Equal(found, domain.T0) => domain.T1,
                true when Scalar.Equal(found, domain.T1) => domain.T0,
                _ => None,
            };
            return opposite.Bind(seed => curve.LocalClosestPoint(valid, seed, out double wrapped)
                && domain.IncludesParameter(wrapped)
                && valid.DistanceToSquared(curve.PointAt(wrapped)) < valid.DistanceToSquared(curve.PointAt(found))
                ? Some(wrapped) : None).IfNone(found);
        }
    }

    private Fin<double> MeasuredValue(ScalarScope scope, Curve curve, Interval range, double parameter, Option<double> near) {
        Interval domain = curve.Domain;
        return from _ in Fault.Unless(range.IsValid && double.IsNormal(range.Length), RhinoReason.OutOfRange, range)
               from share in (ByLength, parameter) switch {
                   (true, var at) when at <= domain.T0 => 0d,
                   (true, var at) when at >= domain.T1 => 1d,
                   (true, _) => from length in (CapturedLength || Length(curve)).ToFin(Fault.Of(RhinoReason.Declined, curve))
                                from partial in Conversions.Present(curve.GetLength(new Interval(domain.T0, parameter)))
                                    .Filter(static value => value >= 0d).ToFin(Fault.Of(RhinoReason.Declined, parameter))
                                select double.Clamp(partial / length, 0d, 1d),
                   _ => domain.NormalizedParameterAt(parameter),
               }
               from wound in near.Filter(_ => curve.IsClosed).Match(
                   Some: value => Share(scope, range, value).Map(reference => share + double.Round(reference - share, MidpointRounding.AwayFromZero)),
                   None: () => share)
               from value in Mappings.Rev().Fold(Conversions.Present(Scaling.Unwarped(range.ParameterAt(wound))),
                       (held, mapping) => held.Bind(at => Conversions.Present(mapping.Reverse(scope, at))))
                   .ToFin(Fault.Of(RhinoReason.OutOfRange, (range, wound)))
               select value;
    }

    private static Option<double> Length(Curve curve) => Conversions.Present(curve.GetLength()).Filter(static length => length > 0d);

    internal Fin<double> Moved(ScalarScope scope, double value, Point3d start, Point3d end, bool snapped, Option<double> near = default)
        => OnCurve(scope, curve => {
            Interval range = Warped(scope);
            Option<double> reference = near | Some(value);
            return (snapped ? end : Parameter(scope, curve, range, value).Map(parameter => curve.PointAt(parameter) + (end - start)))
                .Bind(at => Reached(scope, curve, range, at, reference, local: !snapped)).Map(static reached => reached.Value);
        });
}

public sealed record SnapCurve(Track Track) {
    public CurveExtent Extent { get; init; } = CurveExtent.Segment;
    public CurveSnaps Snaps { get; init; } = CurveSnaps.Near;
    public InferenceKinds Inference { get; init; }

    internal Seq<Point3d> Candidates(ScalarScope scope, Point3d origin, Point3d near, Plane plane)
        => Track.OnCurve<Seq<Point3d>>(scope, curve => curve.ClosestPoint(near, out double seed)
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
