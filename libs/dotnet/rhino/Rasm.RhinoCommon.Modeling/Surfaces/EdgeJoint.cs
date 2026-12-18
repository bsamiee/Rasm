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

    internal Fin<Interval> Span
        => Domain.IfNone(Edge.Domain) switch {
            { IsValid: true, IsIncreasing: true } span when Edge.Domain.IncludesInterval(span) => span,
            var span => Fault.Of(RhinoReason.OutOfRange, (Edge.EdgeIndex, span)),
        };

    public IO<Curve> Section(double at, EdgePick other, double otherAt)
        => Calls.OnGeometry([Edge.Brep, other.Edge.Brep],
            from faces in IO.lift(() => Sides(this, other))
            from continuities in IO.lift(() => (Conversions.Known(Continuity), Conversions.Known(other.Continuity)).Apply(static (_, _) => unit).As())
            from parameters in IO.lift(() => (Conversions.Within(Edge.Domain, at), Conversions.Within(other.Edge.Domain, otherAt)).Apply(static (_, _) => unit).As())
            from section in Calls.Of(() => Brep.CreateBlendShape(faces.First, Edge, at, Reversed, Continuity, faces.Second, other.Edge, otherAt, other.Reversed, other.Continuity))
            select section);

    internal static Fin<(BrepFace First, BrepFace Second)> Sides(EdgePick first, EdgePick second) => (first.Side, second.Side).Apply(static (one, two) => (First: one, Second: two)).As();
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
        [Range(0d, 1d)] public double Roundness { get; init; } = 1d;
        public bool Smooth { get; init; } = true;
        public Option<(Point2d First, Point2d Second)> Picks { get; init; }
    }

    public sealed record Connect : EdgeJoint {
        public Option<(Point3d First, Point3d Second)> Picks { get; init; }
    }

    public sealed record Join : EdgeJoint;

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
        => Calls.OnGeometry(this is Match matching
            ? [subject.First.Edge.Brep, subject.Second.Edge.Brep, .. matching.AdditionalTargets]
            : [subject.First.Edge.Brep, subject.Second.Edge.Brep], this switch {
                Blend blend =>
                    from faces in IO.lift(() => EdgePick.Sides(subject.First, subject.Second))
                    from continuities in IO.lift(() => (Conversions.Known(subject.First.Continuity), Conversions.Known(subject.Second.Continuity)).Apply(static (_, _) => unit).As())
                    from bulges in SurfaceForm.Radii(subject.First.Bulge, subject.Second.Bulge)
                    from oriented in IO.lift(Fault.Unless(blend.PlanarSections.ForAll(static direction => direction.IsValid && !direction.IsZero), RhinoReason.Invalid, blend.PlanarSections))
                    from spans in IO.lift(() => (subject.First.Span, subject.Second.Span).Apply(static (first, second) => (First: first, Second: second)).As())
                    from made in Calls.Many(() => Brep.CreateBlendSurface(
                        faces.First, subject.First.Edge, spans.First, subject.First.Reversed,
                        faces.Second, subject.Second.Edge, spans.Second, subject.Second.Reversed,
                        new BlendSurfaceOptions {
                            Continuity0 = subject.First.Continuity,
                            Continuity1 = subject.Second.Continuity,
                            Bulge0 = subject.First.Bulge,
                            Bulge1 = subject.Second.Bulge,
                            SameHeight = blend.SameHeight,
                            Refine = blend.Refine,
                            InteriorShapes = blend.InteriorShapes,
                            PlanarSections = blend.PlanarSections.IsSome,
                            PlanarSectionDirection = blend.PlanarSections.IfNone(Vector3d.ZAxis),
                        }, conditions.Tolerances.Absolute))
                    select made,
                Match match =>
                    from continuity in IO.lift(Fault.Unless(
                        match.Continuity is Continuity.C0_continuous or Continuity.C1_continuous or Continuity.C2_continuous or Continuity.G1_continuous or Continuity.G2_continuous
                            or Continuity.C1_locus_continuous or Continuity.C2_locus_continuous or Continuity.G1_locus_continuous or Continuity.G2_locus_continuous
                        && match.OtherEnd is Continuity.None or Continuity.C0_continuous or Continuity.C1_continuous or Continuity.C2_continuous or Continuity.G1_continuous or Continuity.G2_continuous
                            or Continuity.C1_locus_continuous or Continuity.C2_locus_continuous or Continuity.G1_locus_continuous or Continuity.G2_locus_continuous,
                        RhinoReason.Unsupported, (match.Continuity, match.OtherEnd)))
                    from iso in IO.lift(Conversions.Known(match.PreserveIso))
                    from curvature in IO.lift(Fault.Unless(match.RefineCurvature.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, match.RefineCurvature))
                    from settings in IO.lift(() => new MatchSrfSettings(match.Continuity, match.OtherEnd) {
                        Average = match.Average,
                        MatchClosestPoints = match.ClosestPoints,
                        PreserveIso = iso,
                        ReverseMatchDirection = match.ReverseDirection,
                        ReverseAverageTargetDirection = match.ReverseAverageTarget,
                    })
                    from refined in IO.lift(() => match.RefineCurvature.Iter(value => settings.EnableRefinement(enabled: true, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, value)))
                    from pair in Joined(() => (
                        Brep.CreateFromMatch(subject.First.Edge, [subject.Second.Edge, .. match.AdditionalTargets], settings, out Brep matched, out Brep target),
                        match.Average || target is not null ? [matched, target] : [matched]))
                    select pair,
                Merge merge => IO.lift(Fault.Unless(merge.Roundness is >= 0d and <= 1d, RhinoReason.OutOfRange, merge.Roundness))
                    .Bind(_ => Calls.Of(() => {
                        (Point2d first, Point2d second) = merge.Picks.IfNone((Point2d.Unset, Point2d.Unset));
                        return Brep.MergeSurfaces(subject.First.Edge.Brep, subject.Second.Edge.Brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                            first, second, merge.Roundness, merge.Smooth);
                    }))
                    .Map(static merged => Seq(merged)),
                Connect { Picks: var picks } => IO.lift(() => Fault.Unless(picks.ForAll(static held => held.First.IsValid && held.Second.IsValid), RhinoReason.Invalid, picks)
                        .Bind(_ => EdgePick.Sides(subject.First, subject.Second)))
                    .Bind(faces => Joined(() => picks.Match<(bool, Seq<Brep?>)>(
                        Some: held => (
                            Brep.ExtendBrepFacesToConnect(faces.First, held.First, faces.Second, held.Second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                                out Brep first, out Brep second),
                            [first, second]),
                        None: () => (
                            Brep.ExtendBrepFacesToConnect(
                                faces.First, subject.First.Edge.EdgeIndex, faces.Second, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                                out Brep first, out Brep second),
                            [first, second])))),
                Join => Calls.Of(() => Brep.CreateFromJoinedEdges(
                        subject.First.Edge.Brep, subject.First.Edge.EdgeIndex, subject.Second.Edge.Brep, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute))
                    .Map(static joined => Seq(joined)),
            }).Map(static made => new Shapes<Brep>(made));

    private IO<Seq<Brep>> Joined(Func<(bool Accepted, Seq<Brep?> Pieces)> host)
        => (from result in IO.lift(host)
            from released in Scopes.Released(() => result.Pieces.Iter(static piece => piece?.Dispose()))
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, this))
            from pieces in Calls.Many(() => result.Pieces)
            select pieces).BracketFail();
}
