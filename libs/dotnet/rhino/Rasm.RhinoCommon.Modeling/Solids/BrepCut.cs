using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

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

[SmartEnum]
public sealed partial class BrepPartition {
    public static readonly BrepPartition Disjoint = new(static brep =>
        Shapes<Brep>.Mapped(() => (Brep.SplitDisjointPieces(brep, out List<int[]> map), map)).Bind(parts => parts.Values.IsEmpty
            ? Scopes.Transfer(Calls.Of(brep.DuplicateBrep), BrepEdit.Outward).Map(whole => new BrepPieces(whole) { Sources = [toSeq(Range(0, brep.Faces.Count))] })
            : IO.pure(new BrepPieces(parts.Values) { Sources = parts.Sources })));
    public static readonly BrepPartition Regions = new(static brep =>
        from regions in IO.lift(() => toSeq(brep.GetRegions()).Filter(static region => region.IsFinite).Strict())
        from pieces in Scopes.Transfer(regions.Map(static region => Calls.Of(region.BoundaryBrep)).Strict())
        select new BrepPieces(pieces) {
            Sources = regions.Map(static region => toSeq(region.GetFaceSides().Select(static side => side.Face.FaceIndex).Distinct())).Strict(),
        });

    [UseDelegateFromConstructor]
    internal partial IO<BrepPieces> Parted(Brep brep);
}

public closed record BrepCut : IOperation<Brep, BrepPieces> {
    public sealed record ByBreps(IterableNE<Brep> Cutters) : BrepCut {
        public bool Trim { get; init; }

        public bool RaiseTolerance { get; init; }
    }

    public sealed record ByPlane(Plane Plane) : BrepCut {
        public bool Cap { get; init; } = true;
    }

    public sealed record ByCurves(IterableNE<Curve> Cutters) : BrepCut;

    public sealed record ByProjection(IterableNE<GeometryBase> Cutters, Vector3d Normal) : BrepCut {
        public bool PlanView { get; init; }
    }

    public sealed record ByWire(WireCutter Cutter, Vector3d Direction) : BrepCut {
        public bool SplitKinkyFaces { get; init; }
    }

    public sealed record IntoPieces(BrepPartition By) : BrepCut;

    public sealed record IntoFaces : BrepCut {
        public bool Meshes { get; init; }
    }

    public sealed record AtTangents : BrepCut {
        public bool Meshes { get; init; }

        public Option<double> Angle { get; init; }
    }

    public sealed record AtEdges(Seq<int> Edges) : BrepCut;

    public IO<BrepPieces> Run(Conditions conditions, Brep brep)
        => Calls.OnGeometry(this switch {
            ByBreps by => [brep, .. by.Cutters],
            ByCurves by => [brep, .. by.Cutters],
            ByProjection by => [brep, .. by.Cutters],
            ByWire { Cutter: WireCutter.Closed closed } => [brep, .. closed.Curves],
            ByWire { Cutter: WireCutter.Open open } => [brep, open.Curve],
            ByPlane or IntoPieces or IntoFaces or AtTangents or AtEdges => [brep],
        }, this switch {
            ByBreps { Trim: true, Cutters: var cutters } => Shapes.Successive((Kept: Seq(brep), Away: Seq<Brep>()), toSeq(cutters), (held, cutter) =>
                Scopes.Captured(
                    Scopes.Acquired(Calls.Copied(cutter, static copy => copy.Flip())).Bind(flipped =>
                        Scopes.Transfer(Seq(cutter, flipped).Map(side =>
                            Scopes.Transfer(held.Kept.Map(piece => Calls.Many(() => piece.Trim(side, conditions.Tolerances.Absolute), minimum: 0)))
                                .Map(static pieces => pieces.Flatten().Strict())))).Bracket(), static parts => parts[1].AsEnumerable())
                    .Map(parts => (Kept: parts[0], Away: held.Away + parts[1])), static prior => prior.Kept.AsEnumerable())
                .Map(static held => new BrepPieces(held.Kept) { CutAway = held.Away }),
            ByBreps { Cutters: var cutters, RaiseTolerance: var raise } => toSeq(cutters) switch {
                [var cutter] => (
                    from split in Scopes.Captured(Calls.Many(() => (brep.Split(cutter, conditions.Tolerances.Absolute, out bool raised), raised), minimum: 0),
                        static made => made.Values.AsEnumerable())
                    let findings = Conversions.Present<Finding>(split.Out, new Finding.ToleranceRaised(2d * conditions.Tolerances.Absolute, [0])).ToSeq()
                    from accepted in IO.lift(Fault.Unless(raise || !split.Out, RhinoReason.Declined, findings))
                    select new BrepPieces(split.Values) { Findings = findings }).BracketFail(),
                var many => Calls.Many(() => brep.Split(many, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            },
            ByPlane { Plane: var plane, Cap: var cap } => Scopes.Transfer(Seq(plane, new Plane(plane.Origin, plane.YAxis, plane.XAxis)).Map(side => {
                IO<Seq<Brep>> half = Calls.Many(() => brep.Trim(side, conditions.Tolerances.Absolute), minimum: 0);
                return cap && brep.IsSolid ? BrepEdit.Outward(half, conditions.Tolerances.Absolute, requireSolid: true) : half;
            }))
                .Map(static parts => new BrepPieces(parts[0]) { CutAway = parts[1] }),
            ByCurves { Cutters: var cutters } => Calls.Many(() => brep.Split(cutters, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            ByProjection { Cutters: var cutters, Normal: var normal, PlanView: var plan } =>
                Calls.Many(() => brep.Split(cutters, normal, plan, conditions.Tolerances.Absolute), minimum: 0).Map(static pieces => new BrepPieces(pieces)),
            ByWire { Cutter: var cutter, Direction: var direction, SplitKinkyFaces: var kinky } =>
                (from cut in Scopes.Captured(() => cutter switch {
                    WireCutter.Closed closed => (
                        Accepted: brep.WireCut(
                            closed.Curves, direction, Conversions.Unset(closed.Depth.Map(static depth => depth.Depth)), closed.Depth.Exists(static depth => depth.BothSides),
                            conditions.Tolerances.Absolute, kinky, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away),
                    WireCutter.Open open => (
                        Accepted: brep.WireCut(
                            open.Curve, direction, open.TrimDirection, Conversions.Unset(open.Depth.Map(static depth => depth.Depth)),
                            Conversions.Unset(open.Depth.Map(static depth => depth.TrimDepth)), open.BothSides, open.Depth.Exists(static depth => depth.TrimBothSides),
                            conditions.Tolerances.Absolute, kinky, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away),
                }, static made => [.. made.Kept ?? [], .. made.Away ?? []])
                 from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, cutter))
                 from kept in Calls.Many(() => cut.Kept, minimum: 0)
                 from away in Calls.Many(() => cut.Away, minimum: 0)
                 select new BrepPieces(kept) { CutAway = away }).BracketFail(),
            IntoPieces { By: var partition } => partition.Parted(brep),
            IntoFaces { Meshes: var meshes } =>
                from pieces in Scopes.Transfer(toSeq(brep.Faces).Map(face => Calls.Of(() => face.DuplicateFace(meshes))))
                select new BrepPieces(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() },
            AtTangents { Angle: var angle, Meshes: var meshes } =>
                Calls.Many(() => brep.GetTangentConnectedComponents(angle.IfNone(conditions.Tolerances.Angle), includeMeshes: meshes), minimum: 0)
                    .Map(static pieces => new BrepPieces(pieces)),
            AtEdges { Edges: var edges } => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges))
                .Bind(held => Calls.Many(() => brep.UnjoinEdges(held), minimum: 0))
                .Map(static pieces => new BrepPieces(pieces)),
        });
}
