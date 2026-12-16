using System.ComponentModel.DataAnnotations;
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

// --- [MODELS] --------------------------------------------------------------------------

public readonly union CurveReach(double, Point3d, Seq<GeometryBase>, Interval, Surface);

public closed record KnotChange {
    public sealed record Degree(int Value) : KnotChange;

    public sealed record Insert(Seq<double> At) : KnotChange {
        public int Multiplicity { get; init; } = 1;
    }

    public sealed record Remove(Interval Span) : KnotChange;

    public sealed record Uniform : KnotChange;

    public sealed record Bezier : KnotChange {
        public bool UnitEndWeights { get; init; }
    }

    public sealed record Like(NurbsCurve Template) : KnotChange {
        public Option<double> EndDistance { get; init; }

        public Option<double> InteriorDistance { get; init; }

        public Option<double> Accuracy { get; init; }

        public int Refinements { get; init; }
    }

    public sealed record Clamp(CurveEnd End) : KnotChange;

    public sealed record RemoveNearest(double Parameter) : KnotChange;

    public sealed record Multiple(int Minimum, int Maximum, double Tolerance) : KnotChange;

    public sealed record Spaced(double Step) : KnotChange {
        public bool Periodic { get; init; }
    }

    public sealed record Rational(bool Value) : KnotChange;

    internal IO<Curve> Applied(Tolerances tolerances, Curve curve) {
        IO<Curve> Changed(Func<NurbsCurve, bool> change) => curve.Nurbs.Bind(nurbs => Calls.Accepted(() => (change(nurbs), (Curve)nurbs))).BracketFail();

        return this switch {
            Degree degree => Changed(nurbs => nurbs.IncreaseDegree(degree.Value)),
            Insert insert => Changed(nurbs => insert.At.ForAll(t => nurbs.Knots.InsertKnot(t, insert.Multiplicity))),
            Remove remove =>
                (from nurbs in curve.Nurbs
                 let knots = nurbs.Knots
                 let inside = toSeq(Enumerable.Range(0, knots.Count).Where(index => remove.Span.IncludesParameter(knots[index]))).Strict()
                 from present in IO.lift(Fault.Unless(!inside.IsEmpty, RhinoReason.OutOfRange, remove.Span))
                 from removed in Calls.Accepted(() => knots.RemoveKnots(inside[0], inside[^1] + 1))
                 select (Curve)nurbs).BracketFail(),
            Uniform => Changed(static nurbs => nurbs.MakeUniform()),
            Bezier bezier => Changed(nurbs => nurbs.MakePiecewiseBezier(bezier.UnitEndWeights)),
            Clamp clamp => Changed(nurbs => nurbs.Knots.ClampEnd(clamp.End)),
            RemoveNearest remove => Changed(nurbs => nurbs.Knots.RemoveKnotAt(remove.Parameter)),
            Multiple multiple => Changed(nurbs => nurbs.Knots.RemoveMultipleKnots(multiple.Minimum, multiple.Maximum, multiple.Tolerance) > 0),
            Spaced spacing => Changed(nurbs => spacing.Periodic ? nurbs.Knots.CreatePeriodicKnots(spacing.Step) : nurbs.Knots.CreateUniformKnots(spacing.Step)),
            Rational rational => Changed(nurbs => rational.Value ? nurbs.Points.MakeRational() : nurbs.Points.MakeNonRational()),
            Like like => Calls.OnGeometry([like.Template], Calls.Of<Curve>(() => like.Template.MatchToCurve(
                curve, like.EndDistance.IfNone(tolerances.Absolute), like.InteriorDistance.IfNone(tolerances.Absolute),
                like.Accuracy.IfNone(tolerances.Absolute), like.Refinements))),
        };
    }
}

public closed record CurveEdit : GeometryEdit<Curve> {

    // --- [CASES]

    public sealed record Extend(CurveEnd End, CurveReach Reach) : CurveEdit {
        public CurveExtensionStyle Style { get; init; } = CurveExtensionStyle.Smooth;
    }

    public sealed record Shorten(CurveEnd End, double Length) : CurveEdit;

    public sealed record TrimTo(Interval Domain) : CurveEdit;

    public sealed record Reparameterize(Interval Domain) : CurveEdit;

    public sealed record MoveEnd(CurveEnd End, Point3d To) : CurveEdit;

    public sealed record Reverse : CurveEdit;

    public sealed record Seam(double At) : CurveEdit;

    public sealed record Repair : CurveEdit;

    public sealed record Close : CurveEdit;

    public sealed record CloseGaps : CurveEdit;

    public sealed record Periodic : CurveEdit {
        public bool Smoothed { get; init; } = true;
    }

    public sealed record Rebuild(int Points) : CurveEdit {
        public int Degree { get; init; } = 3;

        public bool PreserveTangents { get; init; } = true;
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
                 let span = Domain.IfNone(curve.Domain)
                 from valid in IO.lift(Fault.Unless(span.IsIncreasing && curve.Domain.IncludesInterval(span)
                     && NurbsCurveFitParameters.ValidInput(settings.SampleCount, settings.Degree, settings.PointCount, settings.Closed, span), RhinoReason.OutOfRange, span))
                 from fit in Calls.Of(() => (Curve.CreateNurbsCurveFit(curve, span, settings, out Line separation, out double source, out double fitted), (separation, source, fitted)))
                 select fit).Bracket());
    }

    public sealed record Fit : CurveEdit {
        public int Degree { get; init; } = 3;

        public Option<double> Accuracy { get; init; }
    }

    public sealed record Fair : CurveEdit {
        public Option<double> Accuracy { get; init; }

        public double Angle { get; init; } = 0.05;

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

    public sealed record RemoveShort : CurveEdit;

    public sealed record CombineShort : CurveEdit;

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

    public sealed record EndCondition(CurveEnd End, NurbsCurve.NurbsCurveEndConditionType Continuity, Point3d Point, Vector3d Tangent) : CurveEdit {
        public Option<Vector3d> Curvature { get; init; }
    }

    public sealed record Flatten(Plane Plane) : CurveEdit;

    public sealed record Mirrored(Plane Mirror) : CurveEdit;

    public sealed record Symmetric(CurveSymmetry Symmetry) : CurveEdit;

    public sealed record Involute(double Start) : CurveEdit;

    public sealed record Evolute : CurveEdit;

    // --- [STEPS]

    public override unsafe Step<Curve> Stepped(Conditions conditions)
        => this switch {
            Extend { End: var end, Reach: double length, Style: var style } => Step.Then<Curve>(curve => Calls.Of(() => curve.Extend(end, length, style))),
            Extend { End: var end, Reach: Point3d at, Style: var style } => Step.Then<Curve>(curve => Calls.Of(() => curve.Extend(end, style, at))),
            Extend { End: var end, Reach: Seq<GeometryBase> geometry, Style: var style } =>
                Step.Then<Curve>(curve => Calls.OnGeometry(geometry, Calls.Of(() => curve.Extend(end, style, geometry)))),
            Extend { Reach: Interval to } => Step.Then<Curve>(curve => Calls.Of(() => curve.Extend(to))),
            Extend { End: var end, Reach: Surface surface } => surface is BrepFace face
                ? Step.Then<Curve>(curve => Calls.OnGeometry([face], Calls.Of(() => curve.ExtendOnSurface(end, face))))
                : Step.Then<Curve>(curve => Calls.OnGeometry([surface], Calls.Of(() => curve.ExtendOnSurface(end, surface)))),
            Shorten { End: var end and (CurveEnd.Start or CurveEnd.End), Length: var length } => Step.Then<Curve>(curve => Calls.Of(() => curve.Trim(end, length))),
            MoveEnd { End: CurveEnd.Start, To: var to } => Step.Of<Curve>(curve => curve.SetStartPoint(to)),
            MoveEnd { End: CurveEnd.End, To: var to } => Step.Of<Curve>(curve => curve.SetEndPoint(to)),
            Simplify { Options: var options, End: CurveEnd.Both } =>
                Step.Then<Curve>(curve => Calls.Of(() => curve.Simplify(options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))),
            Simplify { Options: var options, End: var end and (CurveEnd.Start or CurveEnd.End) } =>
                Step.Then<Curve>(curve => Calls.Of(() => curve.SimplifyEnd(end, options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))),
            EndCondition { End: var end and (CurveEnd.Start or CurveEnd.End), Continuity: var continuity, Point: var point, Tangent: var tangent, Curvature: var curvature } =>
                Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => Calls.Accepted(() => (curvature.Match(
                    Some: bend => nurbs.SetEndCondition(end is CurveEnd.End, continuity, point, tangent, bend),
                    None: () => nurbs.SetEndCondition(end is CurveEnd.End, continuity, point, tangent)), (Curve)nurbs))).BracketFail()),
            Shorten or MoveEnd or Simplify or EndCondition => Step.Then<Curve>(_ => IO.fail<Curve>(Fault.Of(RhinoReason.OutOfRange, this))),
            TrimTo { Domain: var domain } => domain.IsIncreasing
                ? Step.Of<Curve>(curve => curve.TrimInterval(domain))
                : Step.Then<Curve>(curve => Calls.Of(() => curve.Trim(domain))),
            Reparameterize { Domain: var domain } => Step.Of<Curve>(curve => (curve.Domain = domain) == curve.Domain),
            Reverse => Step.Of<Curve>(static curve => curve.Reverse()),
            Seam { At: var at } => Step.Of<Curve>(curve => curve.ChangeClosedCurveSeam(at)),
            Repair => Step.Of<Curve>(curve => curve.Repair(conditions.Tolerances.Absolute)),
            Close => Step.Of<Curve>(curve => curve.MakeClosed(conditions.Tolerances.Absolute)),
            CloseGaps => Step.Then<Curve>(static curve => curve switch {
                PolyCurve polycurve => IO.lift(polycurve.CloseGaps).Map(_ => curve),
                _ => IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, curve.ObjectType)),
            }),
            Periodic { Smoothed: var smoothed } => Step.Then<Curve>(curve => Calls.Of(() => Curve.CreatePeriodicCurve(curve, smoothed))),
            Rebuild { Points: var points, Degree: var degree, PreserveTangents: var tangents } =>
                Step.Then<Curve>(curve => Calls.Of<Curve>(() => curve.Rebuild(points, degree, tangents))),
            RebuildLike match => Step.Then<Curve>(curve => match.Fitted(curve).Map(static Curve (fit) => fit.Value)),
            Refit refit => Step.Then<Curve>(curve => refit.Fitted(curve).Map(static Curve (fit) => fit.Value)),
            Fit { Degree: var degree, Accuracy: var accuracy } =>
                Step.Then<Curve>(curve => Calls.Of(() => curve.Fit(degree, accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle))),
            Fair { Accuracy: var accuracy, Angle: var angle, HeldAtStart: var start, HeldAtEnd: var end, Iterations: var iterations } =>
                Step.Then<Curve>(curve => Calls.Of(() => curve.Fair(accuracy.IfNone(conditions.Tolerances.Absolute), angle, start, end, iterations))),
            ArcsAndLines { Lengths: var lengths } =>
                Step.Then<Curve>(curve => Calls.Of<Curve>(() => curve.ToArcsAndLines(conditions.Tolerances.Absolute, conditions.Tolerances.Angle, lengths.T0, lengths.T1))),
            Polygonized => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => Calls.OnGeometry([nurbs], IO.lift(() => Native.Geometry<Curve>(this, made =>
                ModelingNative.rhino_fit_create(
                    (void*)Interop.NativeGeometryConstPointer(nurbs), rhino_fit_kind.polyline, conditions.Tolerances.Absolute, (void**)made), nurbs)))).Bracket()),
            RemoveShort => Step.Then<Curve>(curve => IO.lift(() => curve.RemoveShortSegments(conditions.Tolerances.Absolute)).Map(_ => curve)),
            CombineShort => Step.Then<Curve>(curve => IO.lift(() => curve.CombineShortSegments(conditions.Tolerances.Absolute)).Map(_ => curve)),
            RevisionCloud cloud => Step.Then<Curve>(curve => IO.lift(Fault.Unless(Validator.TryValidateObject(cloud, new(cloud), validationResults: null, validateAllProperties: true)
                    && cloud.Arcs.ForAll(static count => count >= 0), RhinoReason.OutOfRange, cloud))
                .Bind(_ => Calls.Of(() => Curve.CreateRevisionCloud(curve, cloud.Arcs.IfNone(0), cloud.Angle, cloud.Flip)))),
            FilletCorners { Radius: var radius } =>
                Step.Then<Curve>(curve => Calls.Of(() => Curve.CreateFilletCornersCurve(curve, radius, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))),
            ChamferCorners { Before: var before, After: var after } => Step.Then<Curve>(curve =>
                from valid in IO.lift(Fault.Unless(
                    (before, after) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, (before, after)))
                let corners = new Spacing.Kinks { Angle = conditions.Tolerances.Angle }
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
                        return curve.Domain.T0.Cons(ends).Zip(starts.Add(curve.Domain.T1)).Map(span => curve.Trim(span.First, span.Second))
                            .Interleave(starts.Zip(ends).Map(Curve (span) => new LineCurve(curve.PointAt(span.First), curve.PointAt(span.Second))));
                    }))
                       from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, pieces)
                       from only in joined.Only
                       select only).Bracket()
                select chamfered),
            Smooth { Smoothing: var smoothing } => smoothing.Curves,
            SoftMove { At: var at, Delta: var delta, Falloff: var falloff, FixEnds: var fixEnds } =>
                Step.Then<Curve>(curve => Calls.Of(() => Curve.CreateSoftEditCurve(curve, at, delta, falloff, fixEnds))),
            Knots { Change: var change } => Step.Then<Curve>(curve => change.Applied(conditions.Tolerances, curve)),
            Flatten { Plane: var plane } => Step.Then<Curve>(curve => Calls.Of(() => Curve.ProjectToPlane(curve, plane))),
            Mirrored { Mirror: var mirror } => Step.Then<Curve>(curve =>
                (from reflected in Scopes.Acquired(Calls.Of(curve.DuplicateCurve))
                 from moved in Calls.Accepted(() => reflected.Transform(Transform.Mirror(mirror)))
                 from turned in Calls.Accepted(reflected.Reverse)
                 from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, Seq(curve, reflected))
                 from only in joined.Only
                 select only).Bracket()),
            Symmetric { Symmetry: var symmetry } => Step.Then<Curve>(curve => curve.Nurbs.Bind(nurbs => Calls.OnGeometry([nurbs], IO.lift(() => Native.Geometry<Curve>(this, made => {
                rhino_curve_edit edit = new() {
                    kind = rhino_curve_edit_kind.symmetrize,
                    data = new() { symmetrize = symmetry.Lowered(conditions.Tolerances.Absolute) },
                };
                return ModelingNative.rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(nurbs), &edit, (void**)made);
            }, nurbs)))).Bracket()),
            Involute { Start: var start } => Step.Then<Curve>(curve =>
                from at in IO.lift(Conversions.Within(curve.Domain, start))
                from kinks in IO.lift(new Spacing.Kinks { Angle = conditions.Tolerances.Angle }.On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(kinks.IsEmpty, RhinoReason.Invalid, kinks.Count))
                from lengths in IO.lift(ArcLengths.Of(curve))
                from wound in IO.lift(lengths.At(at))
                from traced in CurveForm.Traced(conditions, t => lengths.At(t).Map(length => curve.PointAt(t) - curve.TangentAt(t) * (length - wound))
                    .IfFail(Point3d.Unset), Joined(curve.Domain, Seq(at)))
                select (Curve)traced),
            Evolute => Step.Then<Curve>(curve =>
                from inflections in IO.lift(new Spacing.Inflections().On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(inflections.IsEmpty, RhinoReason.Invalid, inflections.Count))
                from bent in IO.lift(Calls.Each(toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)), (span, index) =>
                    Spacing.Measured(curve, span.T0, span.T1).Bind(length =>
                        Fault.Unless(Seq(0.25, 0.5, 0.75).ForAll(share => curve.CurvatureAt(span.ParameterAt(share)).Length * length > RhinoMath.ZeroTolerance), RhinoReason.Invalid, span, index))))
                from maxima in IO.lift(new Spacing.CurvatureMaxima().On(conditions.Tolerances, curve))
                from breaks in IO.lift(new Spacing.Discontinuities(Continuity.G2_continuous).On(conditions.Tolerances, curve))
                from traced in CurveForm.Traced(conditions,
                    t => curve.CurvatureAt(t) is { IsValid: true, SquareLength: > 0d } curvature ? curve.PointAt(t) + curvature / curvature.SquareLength : Point3d.Unset,
                    Joined(curve.Domain, maxima + breaks))
                select (Curve)traced),
        };

    private static Seq<double> Joined(Interval domain, Seq<double> interior)
        => domain.T0.Cons(toSeq(interior.Filter(t => t > domain.T0 && t < domain.T1).Distinct().Order())).Add(domain.T1).Strict();
}
