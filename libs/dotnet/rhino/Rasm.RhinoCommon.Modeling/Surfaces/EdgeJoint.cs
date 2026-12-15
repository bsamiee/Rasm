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

    internal static Fin<(BrepFace First, BrepFace Second)> Faces(EdgePick first, EdgePick second)
        => (first.Side, second.Side).Apply(static (one, two) => (First: one, Second: two)).As();

    public IO<Curve> Section(double at, EdgePick other, double otherAt)
        => IO.lift(() => Faces(this, other))
            .Bind(faces => Products.Of(() => Brep.CreateBlendShape(faces.First, Edge, at, Reversed, Continuity, faces.Second, other.Edge, otherAt, other.Reversed, other.Continuity)));
}

public closed record EdgeJoint : IOperation<(EdgePick First, EdgePick Second), Shapes<Brep>> {
    public abstract IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject);

    public sealed record Blend : EdgeJoint {
        public bool SameHeight { get; init; }
        public bool Refine { get; init; }
        public bool InteriorShapes { get; init; } = true;
        public Option<Vector3d> PlanarSections { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
            => from faces in IO.lift(() => EdgePick.Faces(subject.First, subject.Second))
               from options in IO.lift(() => new BlendSurfaceOptions {
                   Continuity0 = subject.First.Continuity,
                   Continuity1 = subject.Second.Continuity,
                   Bulge0 = subject.First.Bulge,
                   Bulge1 = subject.Second.Bulge,
                   SameHeight = SameHeight,
                   Refine = Refine,
                   InteriorShapes = InteriorShapes,
                   PlanarSections = PlanarSections.IsSome,
               })
               from directed in IO.lift(() => PlanarSections.Iter(direction => options.PlanarSectionDirection = direction))
               from blended in Products.Many(() => Brep.CreateBlendSurface(
                   faces.First, subject.First.Edge, subject.First.Domain.IfNone(subject.First.Edge.Domain), subject.First.Reversed,
                   faces.Second, subject.Second.Edge, subject.Second.Domain.IfNone(subject.Second.Edge.Domain), subject.Second.Reversed, options, conditions.Tolerances.Absolute))
               select new Shapes<Brep>(blended);
    }

    public sealed record Match(Continuity Continuity, Continuity OtherEnd) : EdgeJoint {
        public bool Average { get; init; }
        public bool ClosestPoints { get; init; }
        public PreserveIsoCurveMethod PreserveIso { get; init; } = PreserveIsoCurveMethod.Automatic;
        public bool ReverseDirection { get; init; }
        public bool ReverseAverageTarget { get; init; }
        public Option<double> RefineCurvature { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
            => from settings in IO.lift(() => new MatchSrfSettings(Continuity, OtherEnd) {
                Average = Average,
                MatchClosestPoints = ClosestPoints,
                PreserveIso = PreserveIso,
                ReverseMatchDirection = ReverseDirection,
                ReverseAverageTargetDirection = ReverseAverageTarget,
            })
               from refined in IO.lift(() => RefineCurvature.Iter(curvature => settings.EnableRefinement(true, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, curvature)))
               from matched in Products.Accepted(() => (Brep.CreateFromMatch(subject.First.Edge, subject.Second.Edge, settings, out Brep made, out Brep target), (Made: made, Target: target)))
               from pair in Products.Transfer(Seq(Products.Of(() => matched.Made), Products.Of(() => matched.Target)))
               select new Shapes<Brep>(pair);
    }

    public sealed record Merge : EdgeJoint {
        public double Roundness { get; init; } = 1d;
        public bool Smooth { get; init; } = true;
        public Option<(Point2d First, Point2d Second)> Picks { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
            => Products.Of(() => Brep.MergeSurfaces(
                    subject.First.Edge.Brep, subject.Second.Edge.Brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                    Picks.Map(static picks => picks.First).IfNone(Point2d.Unset), Picks.Map(static picks => picks.Second).IfNone(Point2d.Unset), Roundness, Smooth))
                .Map(static merged => new Shapes<Brep>(merged));
    }

    public sealed record Connect : EdgeJoint {
        public Option<(Point3d First, Point3d Second)> Picks { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
            => from faces in IO.lift(() => EdgePick.Faces(subject.First, subject.Second))
               from connected in Products.Accepted(() => Picks.Match(
                   Some: picks => (
                       Brep.ExtendBrepFacesToConnect(faces.First, picks.First, faces.Second, picks.Second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, out Brep first, out Brep second),
                       (First: first, Second: second)),
                   None: () => (
                       Brep.ExtendBrepFacesToConnect(
                           faces.First, subject.First.Edge.EdgeIndex, faces.Second, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute, conditions.Tolerances.Angle,
                           out Brep first, out Brep second),
                       (First: first, Second: second))))
               from pair in Products.Transfer(Seq(Products.Of(() => connected.First), Products.Of(() => connected.Second)))
               select new Shapes<Brep>(pair);
    }

    public sealed record Join : EdgeJoint {
        public override IO<Shapes<Brep>> Run(Conditions conditions, (EdgePick First, EdgePick Second) subject)
            => Products.Of(() => Brep.CreateFromJoinedEdges(
                    subject.First.Edge.Brep, subject.First.Edge.EdgeIndex, subject.Second.Edge.Brep, subject.Second.Edge.EdgeIndex, conditions.Tolerances.Absolute))
                .Map(static joined => new Shapes<Brep>(joined));
    }
}
