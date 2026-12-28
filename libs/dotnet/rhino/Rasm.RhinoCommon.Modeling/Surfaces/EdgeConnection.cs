using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record EdgeConnection : IOperation<(BoundaryCurve First, BoundaryCurve Second), Shapes<Brep>> {
    public static EdgeConnection Join { get; } = new Plain(nameof(Join));

    private sealed record Plain(string Name) : EdgeConnection {
        public override string ToString() => Name;
    }

    public sealed record Blend : EdgeConnection {
        public bool SameHeight { get; init; }
        public bool Refine { get; init; }
        public bool InteriorShapes { get; init; } = true;
        public Option<Vector3d> PlanarSections { get; init; }

        public IO<Curve> Section(BoundaryCurve first, double at, BoundaryCurve second, double otherAt)
            => Calls.OnGeometry(first.Held + second.Held,
                from sides in IO.lift(() => Sides(first, second))
                from within in IO.lift(() => (Conversions.Within(sides.First.Span, at), Conversions.Within(sides.Second.Span, otherAt)).Apply(static (_, _) => unit).As())
                from section in Calls.Of(() => Brep.CreateBlendShape(sides.First.Face, sides.First.Edge, at, first.Reversed, sides.First.Continuity,
                    sides.Second.Face, sides.Second.Edge, otherAt, second.Reversed, sides.Second.Continuity))
                select section);
    }

    public sealed record Match : EdgeConnection {
        public Seq<BoundaryCurve> Along { get; init; }
        public Option<BlendContinuity> OtherEnd { get; init; }
        public bool Average { get; init; }
        public bool ClosestPoints { get; init; }
        public PreserveIsoCurveMethod PreserveIso { get; init; } = PreserveIsoCurveMethod.Automatic;
        public Option<double> RefineCurvature { get; init; }
    }

    public sealed record Merge : EdgeConnection {
        [Range(0d, 1d)] public double Roundness { get; init; } = 1d;
        public bool Smooth { get; init; } = true;
        public Option<(Point2d First, Point2d Second)> Picks { get; init; }
    }

    public sealed record Connect : EdgeConnection {
        public Option<(Point3d First, Point3d Second)> Picks { get; init; }
    }

    public IO<Shapes<Brep>> Run(Conditions conditions, (BoundaryCurve First, BoundaryCurve Second) subject) {
        (double tolerance, double angle) = (conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
        IO<((BrepEdge Edge, BrepFace Face) First, (BrepEdge Edge, BrepFace Face) Second)> both =
            IO.lift(() => (subject.First.Whole(0), subject.Second.Whole(1)).Apply(static (first, second) => (First: first, Second: second)).As());
        return Calls.OnGeometry(subject.First.Held + subject.Second.Held + (this is Match matching ? matching.Along.Bind(static curve => curve.Held) : []), this switch {
            Blend blend =>
                from sides in IO.lift(() => Sides(subject.First, subject.Second))
                from oriented in IO.lift(Fault.Unless(blend.PlanarSections.ForAll(static direction => direction.IsValid && !direction.IsZero), RhinoReason.Invalid, blend.PlanarSections))
                from blended in Calls.Many(() => Brep.CreateBlendSurface(
                    sides.First.Face, sides.First.Edge, sides.First.Span, subject.First.Reversed, sides.Second.Face, sides.Second.Edge, sides.Second.Span, subject.Second.Reversed,
                    new BlendSurfaceOptions {
                        Continuity0 = sides.First.Continuity,
                        Continuity1 = sides.Second.Continuity,
                        Bulge0 = subject.First.Bulge,
                        Bulge1 = subject.Second.Bulge,
                        SameHeight = blend.SameHeight,
                        Refine = blend.Refine,
                        InteriorShapes = blend.InteriorShapes,
                        PlanarSections = blend.PlanarSections.IsSome,
                        PlanarSectionDirection = blend.PlanarSections.IfNone(Vector3d.ZAxis),
                    }, tolerance))
                select new Shapes<Brep>(blended) { Sources = blended.Map(static _ => Seq(0, 1)).Strict() },
            Match match =>
                from moving in IO.lift(() => subject.First.Edged(0))
                from targets in IO.lift(() => Calls.Each(subject.Second.Cons(match.Along), (curve, at) => Target(curve, subject.Second.Continuity, at + 1)))
                from settings in IO.lift(() => Matched(conditions.Tolerances, match, subject.First, subject.Second))
                from pair in Shapes<Brep>.Accepted(() => (
                    Brep.CreateFromMatch(moving.Edge, targets, settings, out Brep matched, out Brep target),
                    match.Average || target is not null ? [matched, target] : [matched]), this)
                select Shapes<Brep>.Corresponding(pair),
            Merge merge =>
                from round in IO.lift(Fault.Unless(merge.Roundness is >= 0d and <= 1d, RhinoReason.OutOfRange, merge.Roundness))
                from edges in both
                from merged in Calls.Of(() => Brep.MergeSurfaces(edges.First.Edge.Brep, edges.Second.Edge.Brep, tolerance, angle,
                    merge.Picks.Map(static held => held.First).IfNone(Point2d.Unset), merge.Picks.Map(static held => held.Second).IfNone(Point2d.Unset), merge.Roundness, merge.Smooth))
                select new Shapes<Brep>(merged) { Sources = [[0, 1]] },
            Connect { Picks: var picks } =>
                from valid in IO.lift(Fault.Unless(picks.ForAll(static held => held.First.IsValid && held.Second.IsValid), RhinoReason.Invalid, picks))
                from edges in both
                from pair in Shapes<Brep>.Accepted(() => picks.Match<(bool, Seq<Brep?>)>(
                    Some: held => (
                        Brep.ExtendBrepFacesToConnect(edges.First.Face, held.First, edges.Second.Face, held.Second, tolerance, angle, out Brep first, out Brep second),
                        [first, second]),
                    None: () => (
                        Brep.ExtendBrepFacesToConnect(edges.First.Face, edges.First.Edge.EdgeIndex, edges.Second.Face, edges.Second.Edge.EdgeIndex, tolerance, angle, out Brep first, out Brep second),
                        [first, second])), this)
                select Shapes<Brep>.Corresponding(pair),
            Plain =>
                from edges in both
                from joined in Calls.Of(() => Brep.CreateFromJoinedEdges(
                    edges.First.Edge.Brep, edges.First.Edge.EdgeIndex, edges.Second.Edge.Brep, edges.Second.Edge.EdgeIndex, tolerance))
                select new Shapes<Brep>(joined) { Sources = [[0, 1]] },
        });
    }

    private static Fin<((BrepFace Face, BrepEdge Edge, Interval Span, BlendContinuity Continuity) First, (BrepFace Face, BrepEdge Edge, Interval Span, BlendContinuity Continuity) Second)>
        Sides(BoundaryCurve first, BoundaryCurve second) {
        return (Side(first, 0), Side(second, 1)).Apply(static (one, two) => (First: one, Second: two)).As();

        static Fin<(BrepFace Face, BrepEdge Edge, Interval Span, BlendContinuity Continuity)> Side(BoundaryCurve curve, int index)
            => from edged in curve.Edged(index)
               from span in edged.Edge.Subdomain(curve.Domain).MapFail(error => error.Indexed(index))
               from continuity in curve.Asked(BlendContinuity.G4, index)
               from bulge in Fault.Unless(curve.Bulge is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, curve.Bulge, index)
               select (edged.Face, edged.Edge, span, continuity);
    }

    private static Fin<Curve> Target(BoundaryCurve curve, Option<BlendContinuity> shared, int index)
        => Fault.Unless(curve.Domain.IsNone && curve.Seam.IsNone && curve.Continuity == shared, RhinoReason.Unsupported, curve, index)
            .Bind(_ => curve.Continues ? curve.Edged(index).Map(static Curve (edged) => edged.Edge) : curve.Curve);

    private static Fin<MatchSrfSettings> Matched(Tolerances tolerances, Match match, BoundaryCurve moving, BoundaryCurve target)
        => from continuity in target.Asked(BlendContinuity.Curvature, 1)
           from other in Fault.Unless(match.OtherEnd.ForAll(static asked => asked is >= BlendContinuity.Position and <= BlendContinuity.Curvature), RhinoReason.Unsupported, match.OtherEnd)
           from iso in Conversions.Known(match.PreserveIso)
           from curvature in Fault.Unless(match.RefineCurvature.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, match.RefineCurvature)
           let settings = new MatchSrfSettings(Geometric(continuity), match.OtherEnd.Map(Geometric).IfNone(Continuity.None)) {
               Average = match.Average,
               MatchClosestPoints = match.ClosestPoints,
               PreserveIso = iso,
               ReverseMatchDirection = moving.Reversed,
               ReverseAverageTargetDirection = target.Reversed,
           }
           let refined = match.RefineCurvature.Iter(value => settings.EnableRefinement(enabled: true, tolerances.Absolute, tolerances.Angle, value))
           select settings;

    internal static Continuity Geometric(BlendContinuity asked)
        => asked switch {
            BlendContinuity.Position => Continuity.C0_continuous,
            BlendContinuity.Tangency => Continuity.G1_continuous,
            BlendContinuity.Curvature => Continuity.G2_continuous,
            _ => Continuity.None,
        };
}
