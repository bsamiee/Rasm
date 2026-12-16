using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BrepPieces(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Brep> CutAway { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. CutAway];
}

public closed record WireCutter {
    public sealed record Closed(IterableNE<Curve> Curves) : WireCutter {
        public Option<(double Depth, bool BothSides)> Depth { get; init; }
    }

    public sealed record Open(Curve Curve, Vector3d TrimDirection) : WireCutter {
        public bool BothSides { get; init; }

        public Option<(double Depth, double TrimDepth, bool TrimBothSides)> Depth { get; init; }
    }
}

public closed record BrepPartition {
    public sealed record Disjoint : BrepPartition;

    public sealed record Tangent : BrepPartition {
        public bool Meshes { get; init; }
        public Option<double> Angle { get; init; }
    }

    public sealed record Regions : BrepPartition;

    public sealed record Faces : BrepPartition {
        public bool Meshes { get; init; }
    }
}

public closed record BrepCut : IOperation<Brep, BrepPieces> {
    public sealed record ByBreps(IterableNE<Brep> Cutters) : BrepCut {
        public bool Trim { get; init; }
    }

    public sealed record ByPlane(Plane Plane) : BrepCut;

    public sealed record ByCurves(IterableNE<Curve> Cutters) : BrepCut;

    public sealed record ByProjection(IterableNE<GeometryBase> Cutters, Vector3d Normal) : BrepCut {
        public bool PlanView { get; init; }
    }

    public sealed record ByWire(WireCutter Cutter, Vector3d Direction) : BrepCut {
        public bool SplitKinkyFaces { get; init; }
    }

    public sealed record IntoPieces(BrepPartition By) : BrepCut;

    public sealed record AtEdges(Seq<int> Edges) : BrepCut;

    public IO<BrepPieces> Run(Conditions conditions, Brep brep)
        => Products.OnGeometry(this switch {
            ByBreps by => [brep, .. by.Cutters],
            ByCurves by => [brep, .. by.Cutters],
            ByProjection by => [brep, .. by.Cutters],
            ByWire { Cutter: WireCutter.Closed closed } => [brep, .. closed.Curves],
            ByWire { Cutter: WireCutter.Open open } => [brep, open.Curve],
            ByPlane or IntoPieces or AtEdges => [brep],
        }, this switch {
            ByBreps { Trim: true, Cutters: var cutters } => toSeq(cutters).FoldM((Kept: Seq(brep), Away: Seq<Brep>()), (held, cutter) =>
                (from previous in Products.Acquired(IO.pure(held.Kept.Filter(piece => !ReferenceEquals(piece, brep))))
                 from flipped in Products.Acquired(Products.Copied(cutter, static copy => copy.Flip()))
                 from parts in Products.Transfer(Seq(cutter, flipped).Map(side =>
                     Products.Transfer(held.Kept.Map(piece => Products.Many(() => piece.Trim(side, conditions.Tolerances.Absolute), minimum: 0)))
                         .Map(static pieces => pieces.Flatten().Strict())))
                 select parts).Bracket()
                    .Bind(parts => Products.Acquired(IO.pure(parts[1])).Map(away => (Kept: parts[0], Away: held.Away + away))))
                .Map(static held => new BrepPieces(held.Kept) { CutAway = held.Away })
                .BracketFail(),
            ByBreps { Cutters: var cutters } => toSeq(cutters) switch {
                [var cutter] => Products.Many(() => (brep.Split(cutter, conditions.Tolerances.Absolute, out bool raised), raised), minimum: 0)
                    .Map(static split => new BrepPieces(split.Values) { Findings = Conversions.Present<Finding>(split.Out, new Finding.ToleranceRaised()).ToSeq() }),
                var many => Products.Many(() => brep.Split(many, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            },
            ByPlane { Plane: var plane } => Products.Transfer(Seq(
                    Products.Many(() => brep.Trim(plane, conditions.Tolerances.Absolute), minimum: 0),
                    Products.Many(() => brep.Trim(new Plane(plane.Origin, plane.YAxis, plane.XAxis), conditions.Tolerances.Absolute), minimum: 0)))
                .Map(static parts => new BrepPieces(parts[0]) { CutAway = parts[1] }),
            ByCurves { Cutters: var cutters } => Products.Many(() => brep.Split(cutters, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            ByProjection { Cutters: var cutters, Normal: var normal, PlanView: var plan } =>
                Products.Many(() => brep.Split(cutters, normal, plan, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            ByWire { Cutter: var cutter, Direction: var direction, SplitKinkyFaces: var kinky } =>
                from cut in Products.Accepted(() => cutter switch {
                    WireCutter.Closed closed => (
                        brep.WireCut(
                            closed.Curves, direction, Conversions.Unset(closed.Depth.Map(static depth => depth.Depth)), closed.Depth.Exists(static depth => depth.BothSides),
                            conditions.Tolerances.Absolute, kinky, out Brep[] kept, out Brep[] away),
                        (Kept: kept, Away: away)),
                    WireCutter.Open open => (
                        brep.WireCut(
                            open.Curve, direction, open.TrimDirection, Conversions.Unset(open.Depth.Map(static depth => depth.Depth)),
                            Conversions.Unset(open.Depth.Map(static depth => depth.TrimDepth)), open.BothSides, open.Depth.Exists(static depth => depth.TrimBothSides),
                            conditions.Tolerances.Absolute, kinky, out Brep[] kept, out Brep[] away),
                        (Kept: kept, Away: away)),
                })
                from parts in Products.Transfer(Seq(Products.Many(() => cut.Kept, minimum: 0), Products.Many(() => cut.Away, minimum: 0)))
                select new BrepPieces(parts[0]) { CutAway = parts[1] },
            IntoPieces { By: BrepPartition.Disjoint } => new TopologySource.OfBrep(brep).Graph(conditions, Adjacency.Dual).Bind(graph => graph.Components switch {
                [_] => IO.pure(new BrepPieces()),
                var components => Products.Transfer(components.Map(faces => Products.Of(() => brep.DuplicateSubBrep(faces)))).Bind(parts =>
                    IO.lift(() => parts.Filter(static piece => piece.SolidOrientation is BrepSolidOrientation.Inward).Iter(static piece => piece.Flip()))
                        .Map(_ => new BrepPieces(parts) { Sources = components })),
            }),
            IntoPieces { By: BrepPartition.Tangent { Angle: var angle, Meshes: var meshes } } =>
                Products.Many(() => brep.GetTangentConnectedComponents(angle.IfNone(conditions.Tolerances.Angle), includeMeshes: meshes), minimum: 0)
                    .Map(static pieces => new BrepPieces(pieces)),
            IntoPieces { By: BrepPartition.Regions } =>
                from regions in IO.lift(() => toSeq(brep.GetRegions()).Filter(static region => region.IsFinite).Strict())
                from pieces in Products.Transfer(regions.Map(static region => Products.Of(region.BoundaryBrep)).Strict())
                select new BrepPieces(pieces) {
                    Sources = regions.Map(static region => toSeq(region.GetFaceSides().Select(static side => side.Face.FaceIndex).Distinct())).Strict(),
                },
            IntoPieces { By: BrepPartition.Faces faces } =>
                from pieces in Products.Transfer(toSeq(brep.Faces).Map(face => Products.Of(() => face.DuplicateFace(faces.Meshes))))
                select new BrepPieces(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() },
            AtEdges { Edges: var edges } => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges))
                .Bind(held => Products.Many(() => brep.UnjoinEdges(held), minimum: 0))
                .Map(static pieces => new BrepPieces(pieces)),
        });
}

public closed record BrepCombination : IOperation<Seq<Brep>, Shapes<Brep>> {
    public sealed record Joined : BrepCombination;

    public sealed record Appended : BrepCombination;

    public sealed record Merged : BrepCombination;

    public sealed record Enclosed : BrepCombination;

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Brep> breps)
        => Products.OnGeometry([.. breps], this switch {
            Joined => Products.Many(() => (Brep.JoinBreps(breps, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, out List<int[]> map), map))
                .Map(static joined => new Shapes<Brep>(joined.Values) { Sources = toSeq(joined.Out ?? []).Map(static inputs => toSeq(inputs)).Strict() }),
            Appended or Merged => (this is Appended
                ? Products.Transfer(static () => new Brep(), made => IO.lift(() => breps.Iter(made.Append)).Bind(_ => Products.Of(() => made)))
                : Products.Of(() => Brep.MergeBreps(breps, conditions.Tolerances.Absolute)))
                .Map(made => new Shapes<Brep>(made) { Sources = [toSeq(Range(0, breps.Count))] }),
            Enclosed => Products.Many(() => Brep.CreateSolid(breps, conditions.Tolerances.Absolute)).Map(static solids => new Shapes<Brep>(solids)),
        });
}
