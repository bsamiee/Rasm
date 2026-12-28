using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CurveExtension(double, Point3d, Seq<GeometryBase>, Surface);

[SmartEnum]
public sealed partial class CurveCleanup {
    public static readonly CurveCleanup Repair = new(static (curve, tolerance) => Calls.Accepted(() => curve.Repair(tolerance)));
    public static readonly CurveCleanup MakeClosed = new(static (curve, tolerance) => Calls.Accepted(() => curve.MakeClosed(tolerance)));
    public static readonly CurveCleanup CloseGaps = new(static (curve, _) => curve is PolyCurve polycurve
        ? IO.lift(polycurve.CloseGaps).Map(static _ => unit)
        : IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, curve.ObjectType)));
    public static readonly CurveCleanup RemoveShortSegments = new(static (curve, tolerance) => IO.lift(() => curve.RemoveShortSegments(tolerance)).Map(static _ => unit));
    public static readonly CurveCleanup CombineShortSegments = new(static (curve, tolerance) => IO.lift(() => curve.CombineShortSegments(tolerance)).Map(static _ => unit));

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Applied(Curve curve, double tolerance);

    public static implicit operator CurveEdit(CurveCleanup cleanup) => new CurveEdit.Clean(cleanup);
}

public closed record CurveEdit : GeometryEdit<Curve> {
    public sealed record Extend(CurveEnd End, CurveExtension To) : CurveEdit {
        public CurveExtensionStyle Style { get; init; } = CurveExtensionStyle.Smooth;
    }

    public sealed record Cover(Interval Domain) : CurveEdit;

    public sealed record Reparameterize(Interval Domain) : CurveEdit;

    public sealed record SetEnd(CurveEnd End, Point3d At) : CurveEdit {
        public Option<Vector3d> Tangent { get; init; }

        public Option<Vector3d> Curvature { get; init; }
    }

    public sealed record Reverse : CurveEdit;

    public sealed record Seam(double At) : CurveEdit;

    public sealed record Clean(CurveCleanup Cleanup) : CurveEdit;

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

        public IO<(NurbsCurve Value, Line Out)> Fitted(Curve curve)
            => Calls.OnGeometry([curve, Template], Calls.Of(() =>
                (curve.RebuildToMatchTemplateCurve(Template, Flip, PreserveEndTangents, SubDFriendly, out Line separation), separation)));
    }

    public sealed record Refit(NurbsCurveFitParameters Parameters) : CurveEdit {
        public Option<Interval> Domain { get; init; }

        public IO<(NurbsCurve Value, (Line Separation, double Source, double Fitted) Out)> Fitted(Curve curve)
            => Calls.OnGeometry([curve],
                (from settings in use(() => new NurbsCurveFitParameters(Parameters))
                 from span in IO.lift(() => curve.Subdomain(Domain))
                 from valid in IO.lift(Fault.Unless(
                     NurbsCurveFitParameters.ValidInput(settings.SampleCount, settings.Degree, settings.PointCount, settings.Closed, span), RhinoReason.OutOfRange, span))
                 from fit in Calls.Of(()
                     => (Curve.CreateNurbsCurveFit(curve, span, settings, out Line separation, out double source, out double fitted), (separation, source, fitted)))
                 select fit).Bracket());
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

    public sealed record Polygonized : CurveEdit;

    public sealed record FilletCorners(double Radius) : CurveEdit;

    public sealed record ChamferCorners(double Before, double After) : CurveEdit;

    public sealed record RevisionCloud([property: Range(double.Pi / 2d, double.Pi)] double Angle) : CurveEdit {
        public Option<int> Arcs { get; init; }

        public bool Flip { get; init; }
    }

    public sealed record Smooth(Smoothing Smoothing) : CurveEdit;

    public sealed record SoftMove(double At, Vector3d Delta, double Falloff) : CurveEdit {
        public bool FixEnds { get; init; }
    }

    public sealed record Knots(KnotChange Change) : CurveEdit;

    public sealed record ControlPoints(params Seq<(int At, ControlChange Change)> Changes) : CurveEdit;

    public sealed record Flatten(Plane Plane) : CurveEdit;

    public sealed record Mirrored(Plane Mirror) : CurveEdit;

    public sealed record Symmetric(CurveSymmetry Symmetry) : CurveEdit;

    public sealed record Involute(double Start) : CurveEdit;

    public sealed record Evolute : CurveEdit;

    public override unsafe Step<Curve> Stepped(Conditions conditions)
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
            Reverse => Step.Of<Curve>(static curve => curve.Reverse()),
            Seam { At: var at } => Step.Of<Curve>(curve => curve.ChangeClosedCurveSeam(at)),
            Clean { Cleanup: var cleanup } => Step.Write<Curve>(curve => cleanup.Applied(curve, conditions.Tolerances.Absolute)),
            Periodic { Smoothed: var smoothed } => Modified(curve => Curve.CreatePeriodicCurve(curve, smoothed)),
            Rebuild rebuild => Step.Then<Curve>(curve => IO.lift(Fault.Unless(KnotChange.Fits(rebuild.Degree, rebuild.Points), RhinoReason.OutOfRange, rebuild))
                .Bind(_ => Calls.Of<Curve>(() => curve.Rebuild(rebuild.Points, rebuild.Degree, rebuild.PreserveTangents)))),
            RebuildLike match => Step.Then<Curve>(curve => match.Fitted(curve).Map(static Curve (fit) => fit.Value)),
            Refit refit => Step.Then<Curve>(curve => refit.Fitted(curve).Map(static Curve (fit) => fit.Value)),
            Fit { Degree: var degree, Accuracy: var accuracy } =>
                Modified(curve => curve.Fit(degree, accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle)),
            Fair fair => Modified(curve => curve.Fair(fair.Accuracy.IfNone(conditions.Tolerances.Absolute), fair.Angle.IfNone(conditions.Tolerances.Angle),
                fair.HeldAtStart, fair.HeldAtEnd, fair.Iterations)),
            ArcsAndLines { Lengths: var lengths } =>
                Modified(curve => curve.ToArcsAndLines(conditions.Tolerances.Absolute, conditions.Tolerances.Angle, lengths.T0, lengths.T1)),
            Polygonized => Fitted(conditions.Tolerances, rhino_fit_kind.polyline, static curve => curve.Nurbs),
            RevisionCloud cloud => Step.Then<Curve>(curve => IO.lift(Fault.Unless(cloud.Angle is >= double.Pi / 2d and <= double.Pi
                    && cloud.Arcs.ForAll(static count => count >= 0), RhinoReason.OutOfRange, cloud))
                .Bind(_ => Calls.Of(() => Curve.CreateRevisionCloud(curve, cloud.Arcs.IfNone(0), cloud.Angle, cloud.Flip)))),
            FilletCorners { Radius: var radius } =>
                Modified(curve => Curve.CreateFilletCornersCurve(curve, radius, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ChamferCorners { Before: var before, After: var after } => Step.Then<Curve>(curve =>
                from valid in IO.lift(Fault.Unless(
                    (before, after) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, (before, after)))
                let corners = new Spacing.Kinks()
                from found in IO.lift(corners.On(conditions.Tolerances, curve))
                from seated in IO.lift(curve.IsClosed && !found.IsEmpty && found[^1] >= curve.Domain.T1
                    ? from whole in Conversions.Required(Some(curve.GetLength()).Filter(static length => length > 0d))
                      from reached in Spacing.Measured(curve, curve.Domain.T0, found.Init.Last.IfNone(curve.Domain.T0))
                      from seam in CurveMeasure.Length.Resolve(curve, double.Lerp(reached, whole, after / (before + after)))
                      from moved in Fault.Unless(curve.ChangeClosedCurveSeam(seam), RhinoReason.Declined, seam)
                      from again in corners.On(conditions.Tolerances, curve)
                      select again
                    : found)
                from cuts in IO.lift(
                    from reached in Spacing.Reached(curve, seated.Filter(t => t > curve.Domain.T0 && t < curve.Domain.T1).Add(curve.Domain.T1))
                    let spans = reached.Init.Map(corner => new Interval(corner.Length - before, corner.Length + after)).Strict()
                    from apart in Calls.Each(0d.Cons(spans.Map(static span => span.T1)).Zip(spans.Map(static span => span.T0).Add(reached[^1].Length)),
                        static (edge, index) => Fault.Unless(edge.First < edge.Second, RhinoReason.OutOfRange, edge, index))
                    let total = reached[^1].Length
                    let fractions = spans.Bind(span => Seq(span.T0 / total, span.T1 / total))
                    from located in spans.IsEmpty
                        ? Seq<double>()
                        : Conversions.Required(curve.NormalizedLengthParameters([.. fractions], conditions.Tolerances.Absolute)).Map(static parameters => toSeq(parameters))
                    select located)
                from chamfered in cuts.IsEmpty
                    ? IO.pure(curve)
                    : (from pieces in Scopes.Acquired(Calls.Many(() => {
                        Seq<(double Start, double End)> pairs = toSeq(cuts.Batch(2, static pair => (Start: pair[0], End: pair[1]))).Strict();
                        Seq<double> starts = pairs.Map(static pair => pair.Start);
                        Seq<double> ends = pairs.Map(static pair => pair.End);
                        return curve.Domain.T0.Cons(ends).Zip(starts.Add(curve.Domain.T1)).Map(span => curve.Trim(span.First, span.Second));
                    }))
                       from joined in CornerTrim.Joined.Chamfer(conditions, new() { PreserveDirection = true }, pieces.Map(static piece => (piece, CurveEnd.Start)))
                       select joined[0]).Bracket()
                select chamfered),
            Smooth { Smoothing: var smoothing } => smoothing.Curves,
            SoftMove { At: var at, Delta: var delta, Falloff: var falloff, FixEnds: var fixEnds } =>
                Modified(curve => Curve.CreateSoftEditCurve(curve, at, delta, falloff, fixEnds)),
            Knots { Change: var change } => Step.Then<Curve>(curve => change.Applied(conditions.Tolerances, curve)),
            ControlPoints points => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => ControlChange.Edited(points.Changes,
                at => Conversions.Within(at, nurbs.Points.Count).Map(_ => nurbs.Points[at]),
                at => Conversions.Present(nurbs.Points.UVNDirectionsAt(at, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                () => nurbs.IsRational || nurbs.Points.MakeRational(),
                (at, point) => nurbs.Points.SetPoint(at, point.X, point.Y, point.Z, point.Weight)).Map(Curve (_) => nurbs)).BracketFail()),
            Flatten { Plane: var plane } => Modified(curve => Curve.ProjectToPlane(curve, plane)),
            Mirrored { Mirror: var mirror } => Step.Then<Curve>(curve =>
                (from reflected in Scopes.Acquired(Calls.Of(curve.DuplicateCurve))
                 from moved in Calls.Accepted(() => reflected.Transform(Transform.Mirror(mirror)))
                 from turned in Calls.Accepted(reflected.Reverse)
                 from only in new CurveCombination.Joined { PreserveDirection = true }.Single(conditions, [curve, reflected])
                 select only).Bracket()),
            Symmetric { Symmetry: var symmetry }
                => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => IO.lift(() => Native.Geometry<Curve>(this, made => {
                    rhino_curve_edit edit = new() {
                        kind = rhino_curve_edit_kind.symmetrize,
                        data = new() { symmetrize = symmetry.Lowered(conditions.Tolerances.Absolute) },
                    };
                    return ModelingNative.rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(nurbs), &edit, (void**)made);
                }, nurbs))).Bracket()),
            Involute { Start: var start } => Step.Then<Curve>(curve =>
                from at in IO.lift(Conversions.Within(curve.Domain, start))
                from kinks in IO.lift(new Spacing.Kinks().On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(kinks.IsEmpty, RhinoReason.Invalid, kinks.Count))
                from lengths in IO.lift(ArcLengths.Of(curve))
                from wound in IO.lift(lengths.At(at))
                from traced in CurveForm.Traced(conditions, t => lengths.At(t).Map(length => curve.PointAt(t) - curve.TangentAt(t) * (length - wound))
                    .IfFail(Point3d.Unset), Joined(curve.Domain, Seq(at)))
                select (Curve)traced),
            Evolute => Step.Then<Curve>(curve =>
                from inflections in IO.lift(new Spacing.At(CurveFeature.Inflections).On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(inflections.IsEmpty, RhinoReason.Invalid, inflections.Count))
                from bent in IO.lift(Calls.Each(toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)), (span, index) =>
                    Spacing.Measured(curve, span.T0, span.T1).Bind(length =>
                        Fault.Unless(Seq(0.25, 0.5, 0.75).ForAll(share
                            => curve.CurvatureAt(span.ParameterAt(share)).Length * length > RhinoMath.ZeroTolerance), RhinoReason.Invalid, span, index))))
                from maxima in IO.lift(new Spacing.At(CurveFeature.CurvatureMaxima).On(conditions.Tolerances, curve))
                from breaks in IO.lift(new Spacing.Discontinuities(Continuity.G2_continuous).On(conditions.Tolerances, curve))
                from traced in CurveForm.Traced(conditions,
                    t => curve.CurvatureAt(t) is { IsValid: true, SquareLength: > 0d } curvature ? curve.PointAt(t) + curvature / curvature.SquareLength : Point3d.Unset,
                    Joined(curve.Domain, maxima + breaks))
                select (Curve)traced),
        };

    private static Seq<double> Joined(Interval domain, Seq<double> interior) => domain.T0.Cons(toSeq(interior.Filter(t => t > domain.T0 && t < domain.T1).Distinct().Order())).Add(domain.T1).Strict();
}
