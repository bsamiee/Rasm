using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveReach {
    public sealed record Length(double Value) : CurveReach;

    public sealed record Point(Point3d At) : CurveReach;

    public sealed record Boundary(Seq<GeometryBase> Geometry) : CurveReach;

    public sealed record Domain(Interval To) : CurveReach;

    public sealed record FaceEdge(BrepFace Face) : CurveReach;
}

[TypeShape(InferClosedTypePolymorphism = true)]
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

    public sealed record Like(NurbsCurve Template) : KnotChange;

    public sealed record Rational(bool Value) : KnotChange;

    internal IO<NurbsCurve> Applied(Tolerances tolerances, NurbsCurve curve)
        => this switch {
            Degree { Value: var degree } => Products.Accepted(() => curve.IncreaseDegree(degree)).Map(_ => curve),
            Insert { At: var at, Multiplicity: var multiplicity } => Products.Accepted(() => at.ForAll(t => curve.Knots.InsertKnot(t, multiplicity))).Map(_ => curve),
            Remove { Span: var span } => toSeq(Enumerable.Range(0, curve.Knots.Count)).Filter(index => span.IncludesParameter(curve.Knots[index])) switch {
                [] => IO.fail<NurbsCurve>(Fault.Of(RhinoReason.OutOfRange, (nameof(Remove), span))),
                var inside => Products.Accepted(() => curve.Knots.RemoveKnots(inside[0], inside[^1] + 1)).Map(_ => curve),
            },
            Uniform => Products.Accepted(curve.MakeUniform).Map(_ => curve),
            Bezier { UnitEndWeights: var unit } => Products.Accepted(() => curve.MakePiecewiseBezier(unit)).Map(_ => curve),
            Like { Template: var template } => Products.Of(() => template.MatchToCurve(curve, tolerances.Absolute, tolerances.Absolute, tolerances.Absolute, 0)),
            Rational { Value: var rational } => Products.Accepted(() => rational ? curve.Points.MakeRational() : curve.Points.MakeNonRational()).Map(_ => curve),
        };
}

public sealed record CurveFitLimits(int Degree, int Points) {
    public Option<(int Least, int Most)> PointRange { get; init; }

    public NurbsCurveFitParameters.TangentMatch Tangents { get; init; }

    public NurbsCurveFitParameters.KinkSplit Kinks { get; init; }

    public Option<double> KinkAngle { get; init; }

    public NurbsCurveFitParameters.Intensity Smoothing { get; init; }

    public NurbsCurveFitParameters.Intensity Uniformity { get; init; }

    public NurbsCurveFitParameters.Intensity CurvatureBias { get; init; }

    public bool Closed { get; init; }

    public bool SubDFriendly { get; init; }

    public bool TangentsAtKinks { get; init; }

    public bool Optimize { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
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
    }

    public sealed record Refit(CurveFitLimits Limits) : CurveEdit {
        public Option<Interval> Domain { get; init; }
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
        => Step.Then<Curve>(curve => this switch {
            Extend { End: var end, Reach: var reach, Style: var style } => reach switch {
                CurveReach.Length { Value: var length } => Products.Of(() => curve.Extend(end, length, style)),
                CurveReach.Point { At: var at } => Products.Of(() => curve.Extend(end, style, at)),
                CurveReach.Boundary { Geometry: var geometry } => Products.Of(() => curve.Extend(end, style, geometry)),
                CurveReach.Domain { To: var to } => Products.Of(() => curve.Extend(to)),
                CurveReach.FaceEdge { Face: var face } => Products.Of(() => curve.ExtendOnSurface(end, face)),
            },
            Shorten { End: var end and (CurveEnd.Start or CurveEnd.End), Length: var length } => Products.Of(() => curve.Trim(end, length)),
            MoveEnd { End: CurveEnd.Start, To: var to } => Products.Accepted(() => (curve.SetStartPoint(to), curve)),
            MoveEnd { End: CurveEnd.End, To: var to } => Products.Accepted(() => (curve.SetEndPoint(to), curve)),
            Simplify { Options: var options, End: CurveEnd.Both } => Products.Of(() => curve.Simplify(options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            Simplify { Options: var options, End: var end and (CurveEnd.Start or CurveEnd.End) } =>
                Products.Of(() => curve.SimplifyEnd(end, options, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            EndCondition { End: var end and (CurveEnd.Start or CurveEnd.End), Continuity: var continuity, Point: var point, Tangent: var tangent, Curvature: var curvature } =>
                Converted(curve).Bind(nurbs => Products.Accepted(() => (curvature.Match(
                    Some: bend => nurbs.SetEndCondition(end is CurveEnd.End, continuity, point, tangent, bend),
                    None: () => nurbs.SetEndCondition(end is CurveEnd.End, continuity, point, tangent)), (Curve)nurbs))),
            Shorten or MoveEnd or Simplify or EndCondition => IO.fail<Curve>(Fault.Of(RhinoReason.OutOfRange, this)),
            TrimTo { Domain: var domain } => Products.Of(() => curve.Trim(domain)),
            Reparameterize { Domain: var domain } => Products.Accepted(() => ((curve.Domain = domain) == curve.Domain, curve)),
            Reverse => Products.Accepted(() => (curve.Reverse(), curve)),
            Seam { At: var at } => Products.Accepted(() => (curve.ChangeClosedCurveSeam(at), curve)),
            Repair => Products.Accepted(() => (curve.Repair(conditions.Tolerances.Absolute), curve)),
            Close => Products.Accepted(() => (curve.MakeClosed(conditions.Tolerances.Absolute), curve)),
            CloseGaps => curve switch {
                PolyCurve polycurve => IO.lift(polycurve.CloseGaps).Map(_ => curve),
                _ => IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, curve.ObjectType)),
            },
            Periodic { Smoothed: var smoothed } => Products.Of(() => Curve.CreatePeriodicCurve(curve, smoothed)),
            Rebuild { Points: var points, Degree: var degree, PreserveTangents: var tangents } => Products.Of<Curve>(() => curve.Rebuild(points, degree, tangents)),
            RebuildLike { Template: var template, Flip: var flip, PreserveEndTangents: var tangents, SubDFriendly: var friendly } =>
                Products.Of<Curve>(() => curve.RebuildToMatchTemplateCurve(template, flip, tangents, friendly, out _)),
            Refit { Limits: var limits, Domain: var domain } =>
                (from parameters in use(() => new NurbsCurveFitParameters {
                    Degree = limits.Degree,
                    PointCount = limits.Points,
                    TangentMatching = limits.Tangents,
                    KinkSplitting = limits.Kinks,
                    SmoothingIntensity = limits.Smoothing,
                    UniformityIntensity = limits.Uniformity,
                    CurvatureBiasIntensity = limits.CurvatureBias,
                    Closed = limits.Closed,
                    SubDFriendly = limits.SubDFriendly,
                    ApplyTangentMatchingAtKinks = limits.TangentsAtKinks,
                    OptimizeCurve = limits.Optimize,
                })
                 from ranged in IO.lift(() => limits.PointRange.Iter(range => parameters.SetPointCountRange(range.Least, range.Most)))
                 from angled in IO.lift(() => limits.KinkAngle.Iter(angle => parameters.KinkAngleRadians = angle))
                 from fitted in Products.Of<Curve>(() => Curve.CreateNurbsCurveFit(curve, domain.IfNone(curve.Domain), parameters, out _, out _, out _))
                 select fitted).Bracket(),
            Fit { Degree: var degree, Accuracy: var accuracy } => Products.Of(() => curve.Fit(degree, accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle)),
            Fair { Accuracy: var accuracy, Angle: var angle, HeldAtStart: var start, HeldAtEnd: var end, Iterations: var iterations } =>
                Products.Of(() => curve.Fair(accuracy.IfNone(conditions.Tolerances.Absolute), angle, start, end, iterations)),
            ArcsAndLines { Lengths: var lengths } => Products.Of<Curve>(() => curve.ToArcsAndLines(conditions.Tolerances.Absolute, conditions.Tolerances.Angle, lengths.T0, lengths.T1)),
            Polygonized => Products.Retained(curve, Converted(curve).Map(static Curve (nurbs) => nurbs)).Bind(nurbs => Products.OnGeometry([nurbs], IO.lift(() => Native.Geometry<Curve>(this, made =>
                ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(nurbs), rasm_rhino_fit_kind.polyline, conditions.Tolerances.Absolute, (void**)made), nurbs)))).Bracket(),
            RemoveShort => IO.lift(() => curve.RemoveShortSegments(conditions.Tolerances.Absolute)).Map(_ => curve),
            CombineShort => IO.lift(() => curve.CombineShortSegments(conditions.Tolerances.Absolute)).Map(_ => curve),
            RevisionCloud { Angle: var angle, Arcs: var arcs, Flip: var flip } => Products.Of(() => Curve.CreateRevisionCloud(curve, arcs.IfNone(0), angle, flip)),
            FilletCorners { Radius: var radius } => Products.Of(() => Curve.CreateFilletCornersCurve(curve, radius, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ChamferCorners { Before: var before, After: var after } =>
                from valid in IO.lift(Fault.Unless((before, after) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, (before, after)))
                let corners = new Spacing.Kinks { Angle = conditions.Tolerances.Angle }
                from found in IO.lift(corners.On(conditions.Tolerances, curve))
                from seated in IO.lift(curve.IsClosed && found.Exists(t => t >= curve.Domain.T1)
                    ? from whole in Conversions.Required(Some(curve.GetLength()).Filter(static length => length > 0d))
                      from reached in Spacing.Measured(curve, curve.Domain.T0, found.Filter(t => t < curve.Domain.T1).Last.IfNone(curve.Domain.T0))
                      from seam in CurveMeasure.Length.Resolve(curve, double.Lerp(reached, whole, after / (before + after)))
                      from moved in Fault.Unless(curve.ChangeClosedCurveSeam(seam), RhinoReason.Declined, seam)
                      from again in corners.On(conditions.Tolerances, curve)
                      select again
                    : found)
                from cuts in IO.lift(
                    from reached in Spacing.Reached(curve, seated.Filter(t => t > curve.Domain.T0 && t < curve.Domain.T1).Add(curve.Domain.T1))
                    let spans = reached.Init.Map(corner => new Interval(corner.Length - before, corner.Length + after)).Strict()
                    from apart in Products.Each(0d.Cons(spans.Map(static span => span.T1)).Zip(spans.Map(static span => span.T0).Add(reached[^1].Length)),
                        static (edge, index) => Fault.Unless(edge.First < edge.Second, RhinoReason.OutOfRange, edge, index))
                    from located in Products.Each(spans, (span, _) =>
                        (CurveMeasure.Length.Resolve(curve, span.T0), CurveMeasure.Length.Resolve(curve, span.T1)).Apply(static (start, end) => new Interval(start, end)).As())
                    select located)
                from chamfered in cuts.IsEmpty
                    ? IO.pure(curve)
                    : (from pieces in Products.Acquired(Products.Many(() => curve.Split(cuts.Bind(static cut => Seq(cut.T0, cut.T1)))))
                       from lines in Products.Acquired(Products.Many<Curve>(() => cuts.Map(cut => new LineCurve(curve.PointAt(cut.T0), curve.PointAt(cut.T1)))))
                       from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, pieces.Filter(piece => !cuts.Exists(cut => cut.IncludesParameter(piece.Domain.Mid))) + lines)
                       from only in joined.Only
                       select only).Bracket()
                select chamfered,
            Smooth { Smoothing: var smoothing } => smoothing.Curves.Run(curve),
            SoftMove { At: var at, Delta: var delta, Falloff: var falloff, FixEnds: var fixEnds } => Products.Of(() => Curve.CreateSoftEditCurve(curve, at, delta, falloff, fixEnds)),
            Knots { Change: var change } => Converted(curve).Bind(nurbs => change.Applied(conditions.Tolerances, nurbs)).Map(static Curve (nurbs) => nurbs),
            Flatten { Plane: var plane } => Products.Of(() => Curve.ProjectToPlane(curve, plane)),
            Mirrored { Mirror: var mirror } =>
                (from reflected in Products.Acquired(Products.Of(curve.DuplicateCurve))
                 from moved in Products.Accepted(() => reflected.Transform(Transform.Mirror(mirror)))
                 from turned in Products.Accepted(reflected.Reverse)
                 from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, Seq(curve, reflected))
                 from only in joined.Only
                 select only).Bracket(),
            Symmetric { Symmetry: var symmetry } => Products.Retained(curve, Converted(curve).Map(static Curve (nurbs) => nurbs)).Bind(nurbs => Products.OnGeometry([nurbs], IO.lift(() => Native.Geometry<Curve>(this, made => {
                rasm_rhino_curve_edit edit = new() {
                    kind = rasm_rhino_curve_edit_kind.symmetrize,
                    data = new() { symmetrize = symmetry.Lowered(conditions.Tolerances.Absolute) },
                };
                return ModelingNative.rasm_rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(nurbs), &edit, (void**)made);
            }, nurbs)))).Bracket(),
            Involute { Start: var start } =>
                from at in IO.lift(Conversions.Within(curve.Domain, start))
                from kinks in IO.lift(new Spacing.Kinks { Angle = conditions.Tolerances.Angle }.On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(kinks.IsEmpty, RhinoReason.Invalid, kinks.Count))
                from lengths in IO.lift(ArcLengths.Of(curve))
                from wound in IO.lift(lengths.At(at))
                from traced in CurveForm.Traced(conditions, t => curve.PointAt(t) - curve.TangentAt(t) * (lengths.At(t).IfFail(double.NaN) - wound), Joined(curve.Domain, Seq(at)))
                select (Curve)traced,
            Evolute =>
                from inflections in IO.lift(new Spacing.Inflections().On(conditions.Tolerances, curve))
                from smooth in IO.lift(Fault.Unless(inflections.IsEmpty, RhinoReason.Invalid, inflections.Count))
                from bent in IO.lift(Products.Each(toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)), (span, index) =>
                    Spacing.Measured(curve, span.T0, span.T1).Bind(length =>
                        Fault.Unless(Seq(0.25, 0.5, 0.75).ForAll(share => curve.CurvatureAt(span.ParameterAt(share)).Length * length > RhinoMath.ZeroTolerance), RhinoReason.Invalid, span, index))))
                from maxima in IO.lift(new Spacing.CurvatureMaxima().On(conditions.Tolerances, curve))
                from breaks in IO.lift(new Spacing.Discontinuities(Continuity.G2_continuous).On(conditions.Tolerances, curve))
                from traced in CurveForm.Traced(conditions, t => curve.PointAt(t) + curve.CurvatureAt(t) / curve.CurvatureAt(t).SquareLength, Joined(curve.Domain, maxima + breaks))
                select (Curve)traced,
        });

    private static IO<NurbsCurve> Converted(Curve curve)
        => curve switch {
            NurbsCurve nurbs => IO.pure(nurbs),
            _ => Products.Of(curve.ToNurbsCurve),
        };

    private static Seq<double> Joined(Interval domain, Seq<double> interior)
        => domain.T0.Cons(toSeq(interior.Filter(t => t > domain.T0 && t < domain.T1).Distinct().Order())).Add(domain.T1).Strict();
}
