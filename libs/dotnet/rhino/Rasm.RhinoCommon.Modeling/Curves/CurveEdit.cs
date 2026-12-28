using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Rhino.Geometry.Collections;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CurveExtension(double, Point3d, Seq<GeometryBase>, Surface);

public closed record CurveEdit : GeometryEdit<Curve> {

    // --- [CLEANING]

    public static CurveEdit CloseGaps { get; } = new Plain(nameof(CloseGaps), static _ => Step.Write<Curve>(static curve => curve is PolyCurve polycurve
        ? IO.lift(polycurve.CloseGaps).Map(static _ => unit)
        : IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, curve.ObjectType))));
    public static CurveEdit CombineShortSegments { get; } = new Plain(nameof(CombineShortSegments), static conditions =>
        Step.Write<Curve>(curve => IO.lift(() => curve.CombineShortSegments(conditions.Tolerances.Absolute)).Map(static _ => unit)));
    public static CurveEdit Linearize { get; } = new Plain(nameof(Linearize), static conditions => Fitted(conditions.Tolerances, rhino_fit_kind.polyline, static curve => curve.Nurbs));
    public static CurveEdit MakeClosed { get; } = new Plain(nameof(MakeClosed), static conditions => Step.Of<Curve>(curve => curve.MakeClosed(conditions.Tolerances.Absolute)));
    public static CurveEdit RemoveShortSegments { get; } = new Plain(nameof(RemoveShortSegments), static conditions =>
        Step.Write<Curve>(curve => IO.lift(() => curve.RemoveShortSegments(conditions.Tolerances.Absolute)).Map(static _ => unit)));
    public static CurveEdit Repair { get; } = new Plain(nameof(Repair), static conditions => Step.Of<Curve>(curve => curve.Repair(conditions.Tolerances.Absolute)));
    public static CurveEdit Reverse { get; } = new Plain(nameof(Reverse), static _ => Step.Of<Curve>(static curve => curve.Reverse()));

    private sealed record Plain(string Name, Func<Conditions, Step<Curve>> Steps) : CurveEdit {
        public override string ToString() => Name;
    }

    // --- [CHANGES]

    public static CurveEdit Evolute { get; } = new Plain(nameof(Evolute), Evolved);

    public sealed record Extend(CurveEnd End, CurveExtension To) : CurveEdit {
        public CurveExtensionStyle Style { get; init; } = CurveExtensionStyle.Smooth;
    }

    public sealed record Cover(Interval Domain) : CurveEdit;

    public sealed record Reparameterize(Interval Domain) : CurveEdit;

    public sealed record SetEnd(CurveEnd End, Point3d At) : CurveEdit {
        public Option<Vector3d> Tangent { get; init; }

        public Option<Vector3d> Curvature { get; init; }
    }

    public sealed record Seam(CurveAddress At) : CurveEdit;

    public sealed record Periodic : CurveEdit {
        public bool Smoothed { get; init; } = true;
    }

    public sealed record Rebuild(int Points) : CurveEdit, IDomains<Rebuild> {
        [Range(1, KnotChange.MaximumDegree)] public int Degree { get; init; } = 3;

        public bool PreserveTangents { get; init; } = true;

        public static Seq<DomainRule<Rebuild>> Domains { get; } = [DomainRule.Of(static (Rebuild held) => held.Points, static held => KnotChange.PointScale(held.Degree))];
    }

    public sealed record RebuildLike(Curve Template) : CurveEdit {
        public bool Flip { get; init; }

        public bool PreserveEndTangents { get; init; } = true;

        public bool SubDFriendly { get; init; }
    }

    public sealed record Refit(NurbsCurveFitParameters Parameters) : CurveEdit {
        public Option<Interval> Domain { get; init; }
    }

    public sealed record Fit : CurveEdit {
        public int Degree { get; init; } = 3;

        public Option<double> Accuracy { get; init; }
    }

    public sealed record Fair : CurveEdit {
        public Option<double> Accuracy { get; init; }

        public Option<double> Angle { get; init; }

        public int HeldAtStart { get; init; }

        public int HeldAtEnd { get; init; }

        public int Iterations { get; init; } = 1;
    }

    public sealed record Simplify : CurveEdit {
        public CurveSimplifyOptions Options { get; init; } = CurveSimplifyOptions.All;

        public CurveEnd End { get; init; } = CurveEnd.Both;
    }

    public sealed record ArcsAndLines : CurveEdit {
        public Interval Lengths { get; init; } = new(0d, double.MaxValue);
    }

    public sealed record FilletCorners(double Radius) : CurveEdit;

    public sealed record ChamferCorners(double Before, double After) : CurveEdit;

    public sealed record RevisionCloud([property: Range(double.Pi / 2d, double.Pi)] double Angle) : CurveEdit {
        public Option<int> Arcs { get; init; }

        public bool Flip { get; init; }
    }

    public sealed record SoftMove(CurveAddress At, Vector3d Delta, double Falloff) : CurveEdit {
        public bool FixEnds { get; init; }
    }

    public sealed record Knots(KnotChange Change) : CurveEdit;

    public sealed record ControlPoints(params Seq<(int At, ControlChange Change)> Changes) : CurveEdit;

    public sealed record Mirrored(Plane Mirror) : CurveEdit;

    public sealed record Symmetric(Plane Mirror) : CurveEdit;

    public sealed record RotationSymmetric(Plane Axis) : CurveEdit {
        public Option<double> Radius { get; init; }
    }

    public sealed record Involute(CurveAddress Start) : CurveEdit;

    // --- [STEPS]

    public override Step<Curve> Stepped(Conditions conditions)
        => this switch {
            Extend { End: var end, To: double length } when length < 0d => Modified(curve => curve.Trim(end, -length)),
            Extend { End: var end, To: double length, Style: var style } => Modified(curve => curve.Extend(end, length, style)),
            Extend { End: var end, To: Point3d at, Style: var style } => Modified(curve => curve.Extend(end, style, at)),
            Extend { End: var end, To: Seq<GeometryBase> geometry, Style: var style } => Modified(curve => curve.Extend(end, style, geometry), geometry),
            Extend { End: var end, To: Surface surface } => Modified(
                curve => surface is BrepFace face ? curve.ExtendOnSurface(end, face) : curve.ExtendOnSurface(end, surface), [surface]),
            Extend { To: null } => Step.Then<Curve>(static _ => IO.fail<Curve>(Fault.Of(RhinoReason.Missing, nameof(CurveExtension)))),
            Cover { Domain: { IsIncreasing: true } domain } => Step.Then<Curve>(curve => Interval.FromUnion(curve.Domain, domain) is var reach && reach != curve.Domain
                ? Scopes.Transfer(Calls.Of(() => curve.Extend(reach)), extended => (reach == domain ? IO.pure(unit) : Calls.Accepted(() => extended.TrimInterval(domain))).Map(_ => extended))
                : Calls.Accepted(() => curve.TrimInterval(domain)).Map(_ => curve)),
            Cover { Domain: var domain } => Modified(curve => curve.Trim(domain)),
            SetEnd { End: CurveEnd.Start, At: var at, Tangent.IsNone: true, Curvature.IsNone: true } => Step.Of<Curve>(curve => curve.SetStartPoint(at)),
            SetEnd { End: CurveEnd.End, At: var at, Tangent.IsNone: true, Curvature.IsNone: true } => Step.Of<Curve>(curve => curve.SetEndPoint(at)),
            Simplify { Options: var options, End: CurveEnd.Both } =>
                Modified(curve => curve.Simplify(options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            Simplify { Options: var options, End: var end and (CurveEnd.Start or CurveEnd.End) } =>
                Modified(curve => curve.SimplifyEnd(end, options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            SetEnd { End: var end and (CurveEnd.Start or CurveEnd.End), At: var at, Tangent: var tangent, Curvature: var curvature } =>
                Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => Calls.Accepted(() => (nurbs.SetEndCondition(
                    end is CurveEnd.End,
                    curvature.IsSome ? NurbsCurve.NurbsCurveEndConditionType.Curvature : NurbsCurve.NurbsCurveEndConditionType.Tangency,
                    at,
                    tangent.IfNone(() => end is CurveEnd.End ? nurbs.TangentAtEnd : nurbs.TangentAtStart),
                    curvature.IfNone(Vector3d.Unset)), (Curve)nurbs))).BracketFail()),
            Simplify or SetEnd => Step.Then<Curve>(_ => IO.fail<Curve>(Fault.Of(RhinoReason.OutOfRange, this))),
            Reparameterize { Domain: var domain } => Step.Of<Curve>(curve => (curve.Domain = domain) == curve.Domain),
            Seam { At: var at } => Step.Then<Curve>(curve => IO.lift(() => curve.Parameter(at)).Bind(t => Calls.Accepted(() => curve.ChangeClosedCurveSeam(t))).Map(_ => curve)),
            Plain plain => plain.Steps(conditions),
            Periodic { Smoothed: var smoothed } => Modified(curve => Curve.CreatePeriodicCurve(curve, smoothed)),
            Rebuild rebuild => Step.Then<Curve>(curve => IO.lift(Fault.Unless(KnotChange.Fits(rebuild.Degree, rebuild.Points), RhinoReason.OutOfRange, rebuild))
                .Bind(_ => Calls.Of<Curve>(() => curve.Rebuild(rebuild.Points, rebuild.Degree, rebuild.PreserveTangents)))),
            RebuildLike { Template: var template } match => Modified(
                curve => curve.RebuildToMatchTemplateCurve(template, match.Flip, match.PreserveEndTangents, match.SubDFriendly, out _), [template]),
            Refit { Parameters: var parameters, Domain: var domain } => Step.Then<Curve>(curve =>
                (from settings in use(() => new NurbsCurveFitParameters(parameters))
                 from span in IO.lift(() => curve.Subdomain(domain))
                 from valid in IO.lift(Fault.Unless(
                     NurbsCurveFitParameters.ValidInput(settings.SampleCount, settings.Degree, settings.PointCount, settings.Closed, span), RhinoReason.OutOfRange, span))
                 from fit in Calls.Of<Curve>(() => Curve.CreateNurbsCurveFit(curve, span, settings, out _, out _, out _))
                 select fit).Bracket()),
            Fit { Degree: var degree, Accuracy: var accuracy } =>
                Modified(curve => curve.Fit(degree, accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle)),
            Fair fair => Modified(curve => curve.Fair(fair.Accuracy.IfNone(conditions.Tolerances.Absolute), fair.Angle.IfNone(conditions.Tolerances.Angle),
                fair.HeldAtStart, fair.HeldAtEnd, fair.Iterations)),
            ArcsAndLines { Lengths: var lengths } =>
                Modified(curve => curve.ToArcsAndLines(conditions.Tolerances.Absolute, conditions.Tolerances.Angle, lengths.T0, lengths.T1)),
            RevisionCloud cloud => Step.Then<Curve>(curve => IO.lift(Fault.Unless(cloud.Angle is >= double.Pi / 2d and <= double.Pi
                    && cloud.Arcs.ForAll(static count => count >= 0), RhinoReason.OutOfRange, cloud))
                .Bind(_ => Calls.Of(() => Curve.CreateRevisionCloud(curve, cloud.Arcs.IfNone(0), cloud.Angle, cloud.Flip)))),
            FilletCorners { Radius: var radius } =>
                Modified(curve => Curve.CreateFilletCornersCurve(curve, radius, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ChamferCorners { Before: var before, After: var after } => Step.Then<Curve>(curve =>
                from valid in IO.lift(Fault.Unless(
                    (before, after) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, (before, after)))
                let corners = new Spacing.Discontinuities()
                from found in IO.lift(corners.On(conditions.Tolerances, curve))
                from seated in IO.lift(curve.IsClosed && !found.IsEmpty && found[^1] >= curve.Domain.T1
                    ? from whole in Conversions.Required(Some(curve.GetLength()).Filter(static length => length > 0d))
                      from reached in curve.LengthAt(found.Init.Last.IfNone(curve.Domain.T0))
                      from seam in curve.Parameter((CurveMeasure.Length, double.Lerp(reached, whole, after / (before + after))))
                      from moved in Fault.Unless(curve.ChangeClosedCurveSeam(seam), RhinoReason.Declined, seam)
                      from again in corners.On(conditions.Tolerances, curve)
                      select again
                    : found)
                from kept in IO.lift(
                    from reached in Spacing.Reached(curve, seated.Filter(t => t > curve.Domain.T0 && t < curve.Domain.T1).Add(curve.Domain.T1))
                    let spans = reached.Init.Map(corner => new Interval(corner - before, corner + after)).Strict()
                    from apart in Calls.Each(0d.Cons(spans.Map(static span => span.T1)).Zip(spans.Map(static span => span.T0).Add(reached[^1])),
                        static (edge, index) => Fault.Unless(edge.First < edge.Second, RhinoReason.OutOfRange, edge, index))
                    from stops in CurveMeasure.Length.Parameters(curve, spans.Map(static span => span.T0))
                    from starts in CurveMeasure.Length.Parameters(curve, spans.Map(static span => span.T1))
                    select curve.Domain.T0.Cons(starts).Zip(stops.Add(curve.Domain.T1)).Strict())
                from chamfered in kept is [_]
                    ? IO.pure(curve)
                    : (from pieces in Scopes.Acquired(Calls.Many(() => kept.Map(span => curve.Trim(span.First, span.Second))))
                       from joined in new CurveCombination.Chained { Closed = curve.IsClosed, PreserveDirection = true }.Single(conditions, pieces)
                       select joined).Bracket()
                select chamfered),
            SoftMove { At: var at, Delta: var delta, Falloff: var falloff, FixEnds: var fixEnds } =>
                Step.Then<Curve>(curve => IO.lift(() => curve.Parameter(at)).Bind(t => Calls.Of(() => Curve.CreateSoftEditCurve(curve, t, delta, falloff, fixEnds)))),
            Knots { Change: var change } => Step.Then<Curve>(curve => change.Applied(conditions.Tolerances, curve)),
            ControlPoints points => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => ControlChange.Edited(points.Changes,
                at => Conversions.Within(at, nurbs.Points.Count).Map(_ => nurbs.Points[at]),
                at => Conversions.Present(nurbs.Points.UVNDirectionsAt(at, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                () => nurbs.IsRational || nurbs.Points.MakeRational(),
                (at, point) => nurbs.Points.SetPoint(at, point.X, point.Y, point.Z, point.Weight)).Map(Curve (_) => nurbs)).BracketFail()),
            Mirrored { Mirror: var mirror } => Step.Then<Curve>(curve =>
                (from reflected in Scopes.Acquired(Calls.Of(curve.DuplicateCurve))
                 from moved in Calls.Accepted(() => reflected.Transform(Transform.Mirror(mirror)))
                 from turned in Calls.Accepted(reflected.Reverse)
                 from only in new CurveCombination.Joined { PreserveDirection = true }.Single(conditions, [curve, reflected])
                 select only).Bracket()),
            Symmetric { Mirror: var mirror } => Symmetrized(conditions, mirror, RhinoMath.UnsetValue, rotate: false),
            RotationSymmetric { Axis: var axis, Radius: var radius } => Symmetrized(conditions, axis, Conversions.Unset(radius), rotate: true),
            Involute { Start: var start } => Step.Then<Curve>(curve =>
                from at in IO.lift(() => curve.Parameter(start))
                from kinks in IO.lift(new Spacing.Discontinuities().On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(kinks.IsEmpty, RhinoReason.Invalid, kinks.Count))
                from lengths in IO.lift(ArcLengths.Of(curve))
                from wound in IO.lift(lengths.At(at))
                from traced in CurveForm.Traced(conditions, t => lengths.At(t).Map(length => curve.PointAt(t) - curve.TangentAt(t) * (length - wound))
                    .IfFail(Point3d.Unset), Joined(curve.Domain, Seq(at)))
                select (Curve)traced),
        };

    private static Step<Curve> Evolved(Conditions conditions)
        => Step.Then<Curve>(curve =>
            from inflections in IO.lift(Spacing.Inflections.On(conditions.Tolerances, curve))
            from smooth in IO.lift(Fault.Unless(inflections.IsEmpty, RhinoReason.Invalid, inflections.Count))
            from bent in IO.lift(Calls.Each(toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)), (span, index) =>
                Spacing.Measured(curve, span.T0, span.T1).Bind(length =>
                    Fault.Unless(Seq(0.25, 0.5, 0.75).ForAll(share
                        => curve.CurvatureAt(span.ParameterAt(share)).Length * length > RhinoMath.ZeroTolerance), RhinoReason.Invalid, span, index))))
            from maxima in IO.lift(Spacing.CurvatureMaxima.On(conditions.Tolerances, curve))
            from breaks in IO.lift(new Spacing.Discontinuities { Kind = Continuity.G2_continuous }.On(conditions.Tolerances, curve))
            from traced in CurveForm.Traced(conditions,
                t => curve.CurvatureAt(t) is { IsValid: true, SquareLength: > 0d } curvature ? curve.PointAt(t) + curvature / curvature.SquareLength : Point3d.Unset,
                Joined(curve.Domain, maxima + breaks))
            select (Curve)traced);

    private unsafe Step<Curve> Symmetrized(Conditions conditions, Plane plane, double radius, bool rotate)
        => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => IO.lift(() => Native.Geometry<Curve>(this, made => {
            rhino_curve_symmetry symmetry = new() { plane = plane, radius = radius, tolerance = conditions.Tolerances.Absolute, rotate = rotate };
            return ModelingNative.rhino_curve_symmetrize((ON_Geometry*)Interop.NativeGeometryConstPointer(nurbs), &symmetry, (ON_Geometry**)made);
        }, nurbs))).Bracket());

    private static Seq<double> Joined(Interval domain, Seq<double> interior) => domain.T0.Cons(toSeq(interior.Filter(t => t > domain.T0 && t < domain.T1).Distinct().Order())).Add(domain.T1).Strict();
}

public closed record KnotChange {
    public static KnotChange Uniform { get; } = new Plain();

    public sealed record Degree([property: Range(1, MaximumDegree)] int Value) : KnotChange;

    public sealed record Insert(Seq<double> At) : KnotChange {
        public int Multiplicity { get; init; } = 1;
    }

    public sealed record Remove(Interval Span) : KnotChange;
    public sealed record RemoveNearest(double Parameter) : KnotChange;
    public sealed record RemoveMultiple(int Minimum, int Maximum, double Tolerance) : KnotChange;

    public sealed record Bezier(bool UnitEndWeights = false) : KnotChange;

    public sealed record Like(NurbsCurve Template) : KnotChange {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public Option<double> Accuracy { get; init; }
        public int Refinements { get; init; }
    }

    public sealed record Clamp(CurveEnd End) : KnotChange;
    public sealed record Spaced(double Step, bool Periodic = false) : KnotChange;
    public sealed record Rational(bool Value) : KnotChange;

    private sealed record Plain : KnotChange { public override string ToString() => nameof(Uniform); }

    internal const int MaximumDegree = 11;

    // --- [BASIS]

    private static Interval PointCounts(int degree, int limit) => new(degree + 1d, limit);

    internal static Scale PointScale(int degree, int limit = int.MaxValue) {
        Interval counts = PointCounts(degree, limit);
        return Scale.Count.Within(counts.T0, counts.T1);
    }

    internal static bool Fits(int degree, int points, int limit = int.MaxValue) => degree is >= 1 and <= MaximumDegree && PointCounts(degree, limit).IncludesParameter(points);

    private static IO<Unit> Removed(Interval span, IEnumerable<double> knots, Func<int, int, bool> remove, [CallerArgumentExpression(nameof(remove))] string expression = "")
        => IO.lift(() => toSeq(knots).Map((knot, index) => span.IncludesParameter(knot) ? Some(index) : None).Somes().Strict())
            .Bind(inside => inside.IsEmpty ? IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, span)) : Calls.Accepted(() => remove(inside[0], inside[^1] + 1), expression));

    // --- [CURVES]

    internal IO<Curve> Applied(Tolerances tolerances, Curve curve) {
        IO<Curve> Changed(Func<NurbsCurve, bool> change, [CallerArgumentExpression(nameof(change))] string expression = "")
            => curve.Nurbs.Bind(nurbs => Calls.Accepted(() => (change(nurbs), (Curve)nurbs), expression)).BracketFail();

        return this switch {
            Like like => Calls.OnGeometry([like.Template], Calls.Of<Curve>(() => like.Template.MatchToCurve(
                curve, like.EndDistance.IfNone(tolerances.Absolute), like.InteriorDistance.IfNone(tolerances.Absolute), like.Accuracy.IfNone(tolerances.Absolute), like.Refinements))),
            RemoveNearest nearest => Changed(nurbs => nurbs.Knots.RemoveKnotAt(nearest.Parameter)),
            Remove { Span: var span } => curve.Nurbs.Bind(nurbs => Removed(span, nurbs.Knots, nurbs.Knots.RemoveKnots).Map(Curve (_) => nurbs)).BracketFail(),
            RemoveMultiple multiple => Changed(nurbs => nurbs.Knots.RemoveMultipleKnots(multiple.Minimum, multiple.Maximum, multiple.Tolerance) > 0),
            Degree degree => Changed(nurbs => nurbs.IncreaseDegree(degree.Value)),
            Insert insert => Changed(nurbs => insert.At.ForAll(at => nurbs.Knots.InsertKnot(at, insert.Multiplicity))),
            Plain => Changed(static nurbs => nurbs.MakeUniform()),
            Bezier bezier => Changed(nurbs => nurbs.MakePiecewiseBezier(bezier.UnitEndWeights)),
            Clamp clamp => Changed(nurbs => nurbs.Knots.ClampEnd(clamp.End)),
            Spaced spacing => Changed(nurbs => spacing.Periodic ? nurbs.Knots.CreatePeriodicKnots(spacing.Step) : nurbs.Knots.CreateUniformKnots(spacing.Step)),
            Rational rational => Changed(nurbs => rational.Value ? nurbs.Points.MakeRational() : nurbs.Points.MakeNonRational()),
        };
    }

    // --- [SURFACES]

    internal IO<Unit> Applied(NurbsSurface surface, SurfaceDirection direction) {
        NurbsSurfaceKnotList knots = direction.Knots(surface);
        return this switch {
            Remove { Span: var span } => Removed(span, knots, knots.RemoveKnots),
            Degree degree => Calls.Accepted(() => direction.IncreaseDegree(surface, degree.Value)),
            Insert insert => Calls.Accepted(() => insert.At.ForAll(at => knots.InsertKnot(at, insert.Multiplicity))),
            Plain => Calls.Accepted(() => surface.MakeUniform(direction.Index)),
            Clamp clamp => Calls.Accepted(() => knots.ClampEnd(clamp.End)),
            RemoveNearest { Parameter: var parameter } =>
                from at in IO.lift(Conversions.Within(surface.Domain(direction.Index), parameter))
                let degree = surface.Degree(direction.Index)
                let interior = knots.Count - 2 * degree
                from present in IO.lift(Fault.Unless(interior > 0, RhinoReason.Declined, at))
                let nearest = Enumerable.Range(degree, interior).MinBy(index => double.Abs(knots[index] - at))
                from removed in Calls.Accepted(() => knots.RemoveKnots(nearest, nearest + 1))
                select removed,
            RemoveMultiple multiple => Calls.Accepted(() => knots.RemoveMultipleKnots(multiple.Minimum, multiple.Maximum, multiple.Tolerance) > 0),
            Spaced spacing => Calls.Accepted(() => spacing.Periodic ? knots.CreatePeriodicKnots(spacing.Step) : knots.CreateUniformKnots(spacing.Step)),
            Rational rational => Calls.Accepted(() => rational.Value ? surface.MakeRational() : surface.MakeNonRational()),
            Bezier or Like => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (this, nameof(NurbsSurface)))),
        };
    }
}

public closed record CurveDivision : IOperation<Curve, Shapes<Curve>> {
    public static CurveDivision Segments { get; } = new Plain();

    private sealed record Plain : CurveDivision { public override string ToString() => nameof(Segments); }

    public sealed record AtStations(Spacing Spacing) : CurveDivision;

    public sealed record By(params Seq<Operand> Cutters) : CurveDivision;

    public sealed record Beziers : CurveDivision {
        public Option<double> CubicAccuracy { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Curve curve)
        => Calls.OnGeometry([curve, .. this is By division ? division.Cutters.Bind(static cutter => cutter.Geometry) : []], (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
            By { Cutters: var cutters } =>
                (from crossed in Scopes.Acquired(Scopes.Transfer(cutters.Map(cutter => new Crossing(cutter).Run(conditions, curve))))
                 let stations = crossed.Bind(static found => found.Contacts).Bind(static found => found.Span.ToSeq()).Bind(static span => Seq(span.T0, span.T1)).Distinct()
                 from pieces in Calls.Many(() => curve.Split(stations))
                 select pieces).Bracket(),
            Plain => Calls.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                Scopes.Acquired(Calls.Many(() => accuracy.Match(
                        Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                        None: () => BezierCurve.CreateBeziers(curve))))
                    .Bind(beziers => Calls.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                    .Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces)));
}
