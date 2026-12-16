using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EdgePick(BrepEdge Edge) {
    public BlendContinuity Continuity { get; init; } = BlendContinuity.Tangency;
    public Option<BrepFace> Face { get; init; }
    public Option<Interval> Domain { get; init; }
    public bool Reversed { get; init; }
    [Range(double.Epsilon, double.MaxValue)] public double Bulge { get; init; } = 1d;

    private Fin<BrepFace> Side
        => Face.Match(
            Some: face => Fault.Unless(ReferenceEquals(face.Brep, Edge.Brep) && Edge.AdjacentFaces().Contains(face.FaceIndex),
                RhinoReason.Mismatched, (Edge.EdgeIndex, face.FaceIndex)).Map(_ => face),
            None: () => toSeq(Edge.AdjacentFaces()) switch {
                [var single] => Edge.Brep.Faces[single],
                var faces => Fault.Of(RhinoReason.Mismatched, (nameof(BrepEdge.AdjacentFaces), faces.Count)),
            });

    public IO<Curve> Section(double at, EdgePick other, double otherAt)
        => Products.OnGeometry([Edge.Brep, other.Edge.Brep],
            from faces in IO.lift(() => Sides(this, other))
            from parameters in IO.lift(() => (Conversions.Within(Edge.Domain, at), Conversions.Within(other.Edge.Domain, otherAt)).Apply(static (_, _) => unit).As())
            from section in Products.Of(() => Brep.CreateBlendShape(faces.First, Edge, at, Reversed, Continuity, faces.Second, other.Edge, otherAt, other.Reversed, other.Continuity))
            select section);

    internal static Fin<(BrepFace First, BrepFace Second)> Sides(EdgePick first, EdgePick second)
        => (first.Side, second.Side).Apply(static (one, two) => (First: one, Second: two)).As();
}

public closed record EdgeJoint : IOperation<(EdgePick First, EdgePick Second), Shapes<Brep>> {

    // --- [CASES]

    public sealed record Blend : EdgeJoint {
        public bool SameHeight { get; init; }
        public bool Refine { get; init; }
        public bool InteriorShapes { get; init; } = true;
        public Option<Vector3d> PlanarSections { get; init; }
    }

    public sealed record Match(Continuity Continuity, Continuity OtherEnd) : EdgeJoint {
        public Seq<Curve> AdditionalTargets { get; init; }
        public bool Average { get; init; }
        public bool ClosestPoints { get; init; }
        public PreserveIsoCurveMethod PreserveIso { get; init; } = PreserveIsoCurveMethod.Automatic;
        public bool ReverseDirection { get; init; }
        public bool ReverseAverageTarget { get; init; }
        public Option<double> RefineCurvature { get; init; }
    }

    public sealed record Merge : EdgeJoint {
        public double Roundness { get; init; } = 1d;
        public bool Smooth { get; init; } = true;
        public Option<(Point2d First, Point2d Second)> Picks { get; init; }
    }

    public sealed record Connect : EdgeJoint {
        public Option<(Point3d First, Point3d Second)> Picks { get; init; }
    }

    public sealed record Join : EdgeJoint;

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
        => Products.OnGeometry(this is Match matching
            ? [subject.First.Edge.Brep, subject.Second.Edge.Brep, .. matching.AdditionalTargets]
            : [subject.First.Edge.Brep, subject.Second.Edge.Brep], this switch {
            Blend blend =>
                from faces in IO.lift(() => EdgePick.Sides(subject.First, subject.Second))
                from bulges in SurfaceForm.Radii(subject.First.Bulge, subject.Second.Bulge)
                from options in IO.lift(() => new BlendSurfaceOptions {
                    Continuity0 = subject.First.Continuity,
                    Continuity1 = subject.Second.Continuity,
                    Bulge0 = subject.First.Bulge,
                    Bulge1 = subject.Second.Bulge,
                    SameHeight = blend.SameHeight,
                    Refine = blend.Refine,
                    InteriorShapes = blend.InteriorShapes,
                    PlanarSections = blend.PlanarSections.IsSome,
                })
                from oriented in IO.lift(() => blend.PlanarSections.Iter(direction => options.PlanarSectionDirection = direction))
                from made in Products.Many(() => Brep.CreateBlendSurface(
                    faces.First, subject.First.Edge, subject.First.Domain.IfNone(() => subject.First.Edge.Domain), subject.First.Reversed,
                    faces.Second, subject.Second.Edge, subject.Second.Domain.IfNone(() => subject.Second.Edge.Domain), subject.Second.Reversed, options, conditions.Tolerances.Absolute))
                select made,
            Match match =>
                from settings in IO.lift(() => new MatchSrfSettings(match.Continuity, match.OtherEnd) {
                    Average = match.Average,
                    MatchClosestPoints = match.ClosestPoints,
                    PreserveIso = match.PreserveIso,
                    ReverseMatchDirection = match.ReverseDirection,
                    ReverseAverageTargetDirection = match.ReverseAverageTarget,
                })
                from refined in IO.lift(() => match.RefineCurvature.Iter(curvature => settings.EnableRefinement(enabled: true, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, curvature)))
                from pair in Joined(() => (
                    Brep.CreateFromMatch(subject.First.Edge, [subject.Second.Edge, .. match.AdditionalTargets], settings, out Brep matched, out Brep target),
                    match.Average || target is not null ? [matched, target] : [matched]))
                select pair,
            Merge merge => Products.Of(() => {
                (Point2d first, Point2d second) = merge.Picks.IfNone((Point2d.Unset, Point2d.Unset));
                return Brep.MergeSurfaces(subject.First.Edge.Brep, subject.Second.Edge.Brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                    first, second, merge.Roundness, merge.Smooth);
            }).Map(static merged => Seq(merged)),
            Connect { Picks: var picks } =>
                from faces in IO.lift(() => EdgePick.Sides(subject.First, subject.Second))
                from pair in Joined(() => picks.Match<(bool, Seq<Brep?>)>(
                    Some: held => (
                        Brep.ExtendBrepFacesToConnect(faces.First, held.First, faces.Second, held.Second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, out Brep first, out Brep second),
                        [first, second]),
                    None: () => (
                        Brep.ExtendBrepFacesToConnect(
                            faces.First, subject.First.Edge.EdgeIndex, faces.Second, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                            out Brep first, out Brep second),
                        [first, second])))
                select pair,
            Join => Products.Of(() => Brep.CreateFromJoinedEdges(
                    subject.First.Edge.Brep, subject.First.Edge.EdgeIndex, subject.Second.Edge.Brep, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute))
                .Map(static joined => Seq(joined)),
        }).Map(static made => new Shapes<Brep>(made));

    private IO<Seq<Brep>> Joined(Func<(bool Accepted, Seq<Brep?> Pieces)> host)
        => (from result in IO.lift(host)
            from released in Products.Released(() => result.Pieces.Iter(static piece => piece?.Dispose()))
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, this))
            from pieces in Products.Many<Brep>(() => result.Pieces)
            select pieces).BracketFail();
}
