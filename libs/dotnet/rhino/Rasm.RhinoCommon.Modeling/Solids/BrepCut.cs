using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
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

[Description("Divides a brep. One that stays whole comes back as a copy, with its cutters named unused, and Regions finds none in an open brep")]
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

    [Description("Cuts a solid by closed curves swept along a direction, or by one open curve with a trim")]
    public sealed record ByWire(IterableNE<Curve> Curves, Vector3d Direction) : BrepCut {
        [Description("How far the curves are swept, or through the whole solid")]
        public Option<double> Depth { get; init; }
        public bool BothSides { get; init; }
        [Description("Second direction that closes the sheet of an open curve into a cutter")]
        public Option<(Vector3d Direction, Option<double> Depth, bool BothSides)> Trim { get; init; }
        public bool SplitKinkyFaces { get; init; }
    }

    public static BrepCut Disjoint { get; } = new Plain(nameof(Disjoint), Shells);
    public static BrepCut Regions { get; } = new Plain(nameof(Regions), static brep =>
        from regions in IO.lift(() => toSeq(brep.GetRegions()).Filter(static region => region.IsFinite).Strict())
        from pieces in Scopes.Transfer(regions.Map(static region => Calls.Of(region.BoundaryBrep)).Strict())
        select new BrepPieces(pieces) {
            Sources = regions.Map(static region => toSeq(region.GetFaceSides().Select(static side => side.Face.FaceIndex).Distinct())).Strict(),
        });

    private sealed record Plain(string Name, Func<Brep, IO<BrepPieces>> Parts) : BrepCut {
        public override string ToString() => Name;
    }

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
            ByWire by => [brep, .. by.Curves],
            ByPlane or Plain or IntoFaces or AtTangents or AtEdges => [brep],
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
                    from pieces in split.Values.IsEmpty ? Undivided(brep, 1) : IO.pure(new BrepPieces(split.Values) { Findings = findings })
                    select pieces).BracketFail(),
                var many => Divided(brep, many.Count, () => brep.Split(many, conditions.Tolerances.Absolute)),
            },
            ByPlane { Plane: var plane, Cap: var cap } => Scopes.Transfer(Seq(plane, new Plane(plane.Origin, plane.YAxis, plane.XAxis)).Map(side => {
                IO<Seq<Brep>> half = Calls.Many(() => brep.Trim(side, conditions.Tolerances.Absolute), minimum: 0);
                return cap && brep.IsSolid ? BrepEdit.Outward(half, conditions.Tolerances.Absolute, requireSolid: true) : half;
            }))
                .Map(static parts => new BrepPieces(parts[0]) { CutAway = parts[1] }),
            ByCurves { Cutters: var cutters } => Divided(brep, toSeq(cutters).Count, () => brep.Split(cutters, conditions.Tolerances.Absolute)),
            ByProjection { Cutters: var cutters, Normal: var normal, PlanView: var plan } =>
                Divided(brep, toSeq(cutters).Count, () => brep.Split(cutters, normal, plan, conditions.Tolerances.Absolute)),
            ByWire wire => (
                from closed in IO.lift(() => Calls.Each(toSeq(wire.Curves), (curve, index) =>
                    Fault.Unless(wire.Trim.IsSome ? index is 0 : curve.IsClosed, RhinoReason.Mismatched, (nameof(ByWire.Trim), curve.IsClosed), index)))
                from cut in Scopes.Captured(() => wire.Trim.Match(
                    Some: trim => (
                        Accepted: brep.WireCut(toSeq(wire.Curves)[0], wire.Direction, trim.Direction, Conversions.Unset(wire.Depth), Conversions.Unset(trim.Depth), wire.BothSides, trim.BothSides,
                            conditions.Tolerances.Absolute, wire.SplitKinkyFaces, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away),
                    None: () => (
                        Accepted: brep.WireCut(wire.Curves, wire.Direction, Conversions.Unset(wire.Depth), wire.BothSides,
                            conditions.Tolerances.Absolute, wire.SplitKinkyFaces, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away)), static made => [.. made.Kept ?? [], .. made.Away ?? []])
                from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, wire))
                from kept in Calls.Many(() => cut.Kept, minimum: 0)
                from away in Calls.Many(() => cut.Away, minimum: 0)
                select new BrepPieces(kept) { CutAway = away }).BracketFail(),
            Plain plain => plain.Parts(brep),
            IntoFaces { Meshes: var meshes } =>
                from pieces in Scopes.Transfer(toSeq(brep.Faces).Map(face => Calls.Of(() => face.DuplicateFace(meshes))))
                select new BrepPieces(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() },
            AtTangents { Angle: var angle, Meshes: var meshes } =>
                Divided(brep, 0, () => brep.GetTangentConnectedComponents(angle.IfNone(conditions.Tolerances.Angle), includeMeshes: meshes)),
            AtEdges { Edges: var edges } => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges)).Bind(held => Divided(brep, held.Count, () => brep.UnjoinEdges(held))),
        });

    private static IO<BrepPieces> Divided(Brep brep, int cutters, Func<Brep[]?> cut, [CallerArgumentExpression(nameof(cut))] string expression = "")
        => Calls.Many(cut, minimum: 0, expression).Bind(pieces => pieces.IsEmpty ? Undivided(brep, cutters) : IO.pure(new BrepPieces(pieces)));

    private static IO<BrepPieces> Undivided(Brep brep, int cutters)
        => Calls.Copied(brep).Map(whole => new BrepPieces(whole) { Findings = cutters is 0 ? [] : [new Finding.Unused(toSeq(Range(0, cutters)))] });

    internal static IO<BrepPieces> Shells(Brep brep)
        => Shapes<Brep>.Mapped(() => (Brep.SplitDisjointPieces(brep, out List<int[]> map), map)).Bind(parts => parts.Values.IsEmpty
            ? Scopes.Transfer(Calls.Of(brep.DuplicateBrep), BrepEdit.Outward).Map(whole => new BrepPieces(whole) { Sources = [toSeq(Range(0, brep.Faces.Count))] })
            : IO.pure(new BrepPieces(parts.Values) { Sources = parts.Sources }));
}
