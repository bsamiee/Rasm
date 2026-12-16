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

    internal Fin<BrepFace> Side
        => Face.Match(
            Some: static held => Fin.Succ(held),
            None: () => toSeq(Edge.AdjacentFaces()) switch {
                [var single] => Edge.Brep.Faces[single],
                var faces => Fault.Of(RhinoReason.Mismatched, (nameof(BrepEdge.AdjacentFaces), faces.Count)),
            });

    internal Interval Span => Domain.IfNone(Edge.Domain);

    public IO<Curve> Section(double at, EdgePick other, double otherAt)
        => IO.lift(() => Sides(this, other))
            .Bind(faces => Products.Of(() => Brep.CreateBlendShape(faces.First, Edge, at, Reversed, Continuity, faces.Second, other.Edge, otherAt, other.Reversed, other.Continuity)));

    internal static Fin<(BrepFace First, BrepFace Second)> Sides(EdgePick first, EdgePick second)
        => (first.Side, second.Side).Apply(static (one, two) => (First: one, Second: two)).As();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record EdgeJoint : IOperation<(EdgePick First, EdgePick Second), Shapes<Brep>> {

    // --- [CASES]

    public sealed record Blend : EdgeJoint {
        public bool SameHeight { get; init; }
        public bool Refine { get; init; }
        public bool InteriorShapes { get; init; } = true;
        public Option<Vector3d> PlanarSections { get; init; }
    }

    public sealed record Match(Continuity Continuity, Continuity OtherEnd) : EdgeJoint {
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
        => (this switch {
            Blend blend =>
                from faces in IO.lift(() => EdgePick.Sides(subject.First, subject.Second))
                from options in IO.lift(() => new BlendSurfaceOptions {
                    Continuity0 = subject.First.Continuity,
                    Continuity1 = subject.Second.Continuity,
                    Bulge0 = subject.First.Bulge,
                    Bulge1 = subject.Second.Bulge,
                    SameHeight = blend.SameHeight,
                    Refine = blend.Refine,
                    InteriorShapes = blend.InteriorShapes,
                    PlanarSections = blend.PlanarSections.IsSome,
                    PlanarSectionDirection = blend.PlanarSections.IfNone(static () => new BlendSurfaceOptions().PlanarSectionDirection),
                })
                from made in Products.Many(() => Brep.CreateBlendSurface(
                    faces.First, subject.First.Edge, subject.First.Span, subject.First.Reversed,
                    faces.Second, subject.Second.Edge, subject.Second.Span, subject.Second.Reversed, options, conditions.Tolerances.Absolute))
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
                from made in Products.Accepted(() => (Brep.CreateFromMatch(subject.First.Edge, subject.Second.Edge, settings, out Brep matched, out Brep target), (Matched: matched, Target: target)))
                from pair in Products.Transfer(Seq(Products.Of(() => made.Matched), Products.Of(() => made.Target)))
                select pair,
            Merge { Roundness: var roundness, Smooth: var smooth, Picks: var picks } => Products.Of(() => picks.Match(
                    Some: held => Brep.MergeSurfaces(
                        subject.First.Edge.Brep, subject.Second.Edge.Brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, held.First, held.Second, roundness, smooth),
                    None: () => Brep.MergeSurfaces(
                        subject.First.Edge.Brep, subject.Second.Edge.Brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, Point2d.Unset, Point2d.Unset, roundness, smooth)))
                .Map(static merged => Seq(merged)),
            Connect { Picks: var picks } =>
                from faces in IO.lift(() => EdgePick.Sides(subject.First, subject.Second))
                from made in Products.Accepted(() => picks.Match(
                    Some: held => (
                        Brep.ExtendBrepFacesToConnect(faces.First, held.First, faces.Second, held.Second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, out Brep first, out Brep second),
                        (First: first, Second: second)),
                    None: () => (
                        Brep.ExtendBrepFacesToConnect(
                            faces.First, subject.First.Edge.EdgeIndex, faces.Second, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                            out Brep first, out Brep second),
                        (First: first, Second: second))))
                from pair in Products.Transfer(Seq(Products.Of(() => made.First), Products.Of(() => made.Second)))
                select pair,
            Join => Products.Of(() => Brep.CreateFromJoinedEdges(
                    subject.First.Edge.Brep, subject.First.Edge.EdgeIndex, subject.Second.Edge.Brep, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute))
                .Map(static joined => Seq(joined)),
        }).Map(static made => new Shapes<Brep>(made));
}
