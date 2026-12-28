using Rasm.Geometry.Curves;
using Rasm.Geometry.Paths;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurveMeasure {
    public static readonly CurveMeasure Parameter = new(
        static (_, span, values) => Calls.Each(values, (t, index) => Fault.Ensure(t, span.IncludesParameter, RhinoReason.OutOfRange, index)),
        static (_, _, parameters) => parameters);

    public static readonly CurveMeasure NormalizedParameter = new(
        static (_, span, values) => Shares(values).Map(shares => shares.Map(span.ParameterAt).Strict()),
        static (_, span, parameters) => parameters.Map(span.NormalizedParameterAt).Strict());

    public static readonly CurveMeasure Length = new(
        static (curve, span, values) =>
            from whole in Spacing.Measured(curve, span.T0, span.T1)
            from held in Calls.Each(values, (length, index) => Fault.Ensure(length, reach => reach >= 0d && reach <= whole * (1d + RhinoMath.SqrtEpsilon), RhinoReason.OutOfRange, index))
            from found in Walked(curve, span, held.Map(length => length > 0d ? double.Min(length / whole, 1d) : 0d))
            select found,
        static (curve, span, parameters) => Ascending(parameters, rising => Spacing.Reached(curve, rising, span.T0)));

    public static readonly CurveMeasure NormalizedLength = new(
        static (curve, span, values) => Shares(values).Bind(shares => Walked(curve, span, shares)),
        static (curve, span, parameters) => Ascending(parameters, rising =>
            from reached in Spacing.Reached(curve, rising.Add(span.T1), span.T0)
            let whole = reached[^1]
            from extended in Fault.Unless(whole > 0d, RhinoReason.Invalid, span)
            select reached.Init.Map(length => length / whole).Strict()));

    public static readonly CurveMeasure NurbsForm = new(
        static (curve, span, values) => Calls.Each(values, (value, index) =>
            Fault.Unless(curve.GetCurveParameterFromNurbsFormParameter(value, out double t) && span.IncludesParameter(t), RhinoReason.OutOfRange, value, index).Map(_ => t)),
        static (curve, _, parameters) => Calls.Each(parameters, (t, index) =>
            Fault.Unless(curve.GetNurbsFormParameterFromCurveParameter(t, out double at), RhinoReason.Declined, t, index).Map(_ => at)));

    [UseDelegateFromConstructor]
    private partial Fin<Seq<double>> Located(Curve curve, Interval span, Seq<double> values);

    [UseDelegateFromConstructor]
    private partial Fin<Seq<double>> Read(Curve curve, Interval span, Seq<double> parameters);

    public Fin<Seq<double>> Parameters(Curve curve, Seq<double> coordinates, Option<Interval> within = default) => curve.Subdomain(within).Bind(span => Located(curve, span, coordinates));

    public Fin<Seq<double>> Coordinates(Curve curve, Seq<double> parameters, Option<Interval> within = default) => curve.Subdomain(within).Bind(span => Read(curve, span, parameters));

    private static Fin<Seq<double>> Shares(Seq<double> values)
        => Calls.Each(values, static (share, index) => Fault.Ensure(share, static held => held is >= 0d and <= 1d, RhinoReason.OutOfRange, index));

    private static Fin<Seq<double>> Walked(Curve curve, Interval span, Seq<double> shares)
        => Ascending(shares, rising => Conversions.Required(curve.NormalizedLengthParameters([.. rising], absoluteTolerance: 0d, span)).Map(static found => toSeq(found)));

    private static Fin<Seq<double>> Ascending(Seq<double> values, Func<Seq<double>, Fin<Seq<double>>> solve) {
        Seq<double> rising = toSeq(values.Distinct().Order()).Strict();
        return rising.IsEmpty ? rising
            : from found in solve(rising)
              from paired in Fault.Unless(found.Count == rising.Count, RhinoReason.Mismatched, (rising.Count, found.Count))
              let answers = rising.Zip(found).ToFrozenDictionary(static row => row.First, static row => row.Second)
              select values.Map(value => answers[value]).Strict();
    }
}

public readonly union CurveAddress(double, (CurveMeasure Measure, double Value), (int Segment, double Parameter), Point3d, (Point3d To, double Within));

public sealed record CurvePoint(
    double Parameter, Point3d Point, CurveEvaluationSide Side, Seq<Vector3d> Derivatives,
    Option<Vector3d> Tangent = default, Option<Vector3d> Curvature = default, Option<double> Torsion = default,
    Option<Vector3d> Jerk = default, Option<Vector3d> Yank = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurveReading {
    extension(Curve curve) {
        internal IO<NurbsCurve> Nurbs => curve is NurbsCurve nurbs ? IO.pure(nurbs) : Scopes.Acquired(Calls.Of(curve.ToNurbsCurve));

        internal Fin<Interval> Subdomain(Option<Interval> requested) {
            Interval domain = curve.Domain;
            Interval span = requested.IfNone(domain);
            return span.IsIncreasing && domain.IncludesInterval(span)
                ? span
                : Fault.Of(RhinoReason.OutOfRange, (span, domain), curve is BrepEdge edge ? Some(edge.EdgeIndex) : None);
        }

        public Fin<double> Parameter(CurveAddress at)
            => at switch {
                double t => Conversions.Within(curve.Domain, t),
                ValueTuple<CurveMeasure, double>(var measure, var value) => measure.Parameters(curve, [value]).Map(static found => found[0]),
                ValueTuple<int, double>(var segment, var t) when curve is PolyCurve polycurve =>
                    from held in polycurve.Within(ComponentIndexType.PolycurveSegment, [segment])
                    from piece in Conversions.Required(polycurve.SegmentCurve(segment), segment)
                    from local in Conversions.Within(piece.Domain, t)
                    from global in Conversions.Required(Conversions.Present(polycurve.PolyCurveParameter(segment, local)))
                    select global,
                ValueTuple<int, double> => Fault.Of(RhinoReason.Mismatched, curve.ObjectType),
                Point3d to => curve.Foot(to, None),
                ValueTuple<Point3d, double>(var to, var within) => curve.Foot(to, Some(within)),
                null => Fault.Of(RhinoReason.Missing, nameof(CurveAddress)),
            };

        private Fin<double> Foot(Point3d to, Option<double> within)
            => Closest.Foot(curve, to, within).Bind(found => found.Bind(static point => point.Parameters.Head).ToFin(Fault.Of(RhinoReason.Declined, to)));

        public Fin<double> LengthAt(CurveAddress at) => curve.Parameter(at).Bind(t => Spacing.Measured(curve, curve.Domain.T0, t));

        public Fin<CurvePoint> At(CurveAddress at, int order = 2, CurveEvaluationSide side = CurveEvaluationSide.Default)
            => from t in curve.Parameter(at)
               from supported in Fault.Unless(order >= 0 && order < System.Array.MaxLength, RhinoReason.OutOfRange, order)
               from direction in Conversions.Known(side)
               from jet in Conversions.Required(curve.DerivativeAt(t, order, direction))
               from complete in Fault.Unless(jet.Length - 1 == order, RhinoReason.Mismatched, (order, jet.Length))
               let sample = new CurvePoint(t, new Point3d(jet[0]), direction, toSeq(jet).Tail.Strict())
               from station in order is 0 ? sample : Evaluated(curve, sample)
               select station;

        // --- [PAIRS]

        public Fin<((double Distance, double OnCurve, double OnOther) Farthest, (double Distance, double OnCurve, double OnOther) Nearest, bool SameDirection)>
            Distances(Tolerances tolerances, Curve other)
            => Fault.Unless(Curve.GetDistancesBetweenCurves(curve, other, tolerances.Absolute,
                    out double farthest, out double farthestHere, out double farthestThere, out double nearest, out double nearestHere, out double nearestThere),
                    RhinoReason.Declined, tolerances.Absolute)
                .Map(_ => ((farthest, farthestHere, farthestThere), (nearest, nearestHere, nearestThere), Curve.DoDirectionsMatch(curve, other)));

        public Fin<RegionContainment> Containment(Tolerances tolerances, Curve other, Plane plane)
            => from planar in curve.Coplanar(tolerances, other, plane)
               from closed in Calls.Each(Seq(curve, other), static (ring, index) => Fault.Unless(ring.IsClosed, RhinoReason.Mismatched, nameof(Curve.IsClosed), index))
               select Curve.PlanarClosedCurveRelationship(curve, other, plane, tolerances.Absolute);

        public Fin<bool> Collides(Tolerances tolerances, Curve other, Plane plane)
            => curve.Coplanar(tolerances, other, plane).Map(_ => Curve.PlanarCurveCollision(curve, other, plane, tolerances.Absolute));

        private Fin<Unit> Coplanar(Tolerances tolerances, Curve other, Plane plane)
            => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Bind(_ => Calls.Each(Seq(curve, other), (held, index) =>
                Fault.Unless(held.IsInPlane(plane, tolerances.Absolute), RhinoReason.Mismatched, plane, index)).Map(static _ => unit));

        // --- [SHAPES]

        public unsafe IO<Seq<Plane>> Mirrors(Tolerances tolerances)
            => Calls.OnGeometry([curve], curve.Nurbs.Bind(nurbs => IO.lift(() => Native.Rows<Plane, Plane>(curve.ObjectType, static plane => plane, planes =>
                ModelingNative.rhino_curve_symmetries_read((ON_Geometry*)Interop.NativeGeometryConstPointer(nurbs), tolerances.Absolute, tolerances.Angle, *planes), nurbs))).Bracket());

        public IO<VectorSubpath> Subpath(Tolerances tolerances, Plane frame)
            => Calls.OnGeometry([curve], (
                from valid in IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
                from flat in Scopes.Acquired(Calls.Of(() => Curve.ProjectToPlane(curve, frame)))
                from parted in Scopes.Acquired(Calls.Maybe(() => flat.Simplify(
                    CurveSimplifyOptions.SplitAtFullyMultipleKnots | CurveSimplifyOptions.RebuildLines | CurveSimplifyOptions.RebuildArcs, tolerances.Absolute, tolerances.Angle)))
                from path in IO.lift(parted.IfNone(flat).ToParametric(tolerances.Absolute, frame)
                    .Bind(shape => VectorSubpath.Of(shape, tolerances.Absolute).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, frame))))
                select path).Bracket());

        public Fin<ParametricCurve> ToParametric(double tolerance, Option<Plane> frame = default)
            => curve is PolyCurve whole
                ? toSeq(Enumerable.Range(0, whole.SegmentCount)).Traverse(at => Conversions.Required(whole.SegmentCurve(at), at).Bind(piece => piece.ToParametric(tolerance, frame))).As()
                    .Bind(pieces => ParametricCurve.Joined.Validated(pieces, tolerance)).Map(static ParametricCurve (joined) => joined)
                    .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, tolerance))
                : curve.Spline(frame.Map(static held => Transform.PlaneToPlane(held, Plane.WorldXY)).IfNone(Transform.Identity));

        private Fin<ParametricCurve> Spline(Transform local) {
            using NurbsCurve? converted = curve is NurbsCurve ? null : curve.ToNurbsCurve();
            return from nurbs in Conversions.Required(curve as NurbsCurve ?? converted)
                   let controls = toSeq(nurbs.Points).Strict()
                   from spline in (
                       from axis in KnotVector.Validated(nurbs.Degree, [nurbs.Knots.SuperfluousKnot(start: true), .. nurbs.Knots, nurbs.Knots.SuperfluousKnot(start: false)])
                       from net in ControlNet.Of([axis], controls.Map(control => (local * control.Location).ToVector3D()), controls.Map(static control => control.Weight))
                       from made in ParametricCurve.Spline.Validated(net)
                       select (ParametricCurve)made).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, curve.ObjectType))
                   select spline;
        }
    }

    private static Fin<CurvePoint> Evaluated(Curve curve, CurvePoint sample) {
        double t = sample.Parameter;
        Interval domain = curve.Domain;
        Seq<Vector3d> jet = sample.Derivatives;
        Vector3d tangent = jet[0];
        return !tangent.Unitize() ? sample
            : sample.Side is CurveEvaluationSide.Default || !domain.IncludesParameter(t, strict: true) ? Read(curve)
            : Conversions.Required(curve.Trim(sample.Side is CurveEvaluationSide.Below ? new Interval(domain.T0, t) : new Interval(t, domain.T1)))
                .Map(piece => { using (piece) return Read(piece); });

        CurvePoint Read(Curve source) => sample with {
            Tangent = Some(tangent),
            Curvature = jet.Count >= 2 ? Conversions.Present(source.CurvatureAt(t)) : None,
            Torsion = jet.Count >= 3 && !Vector3d.CrossProduct(jet[0], jet[1]).IsZero ? Conversions.Present(source.TorsionAt(t)) : None,
            Jerk = jet.Count >= 3 ? Conversions.Present(source.JerkAt(t)) : None,
            Yank = jet.Count >= 4 ? Conversions.Present(source.YankAt(t)) : None,
        };
    }
}
