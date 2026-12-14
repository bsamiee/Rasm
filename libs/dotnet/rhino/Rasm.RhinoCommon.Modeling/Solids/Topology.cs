using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record BrepCut {
    public sealed record ByBrep(Brep Cutter) : BrepCut;
    public sealed record ByBreps(IterableNE<Brep> Cutters) : BrepCut;
    public sealed record ByCurves(IterableNE<Curve> Cutters) : BrepCut;
    public sealed record ByProjection(IterableNE<GeometryBase> Cutters, Vector3d Normal, bool PlanView) : BrepCut;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ConnectAt {
    public sealed record Edges(int Edge0, int Edge1) : ConnectAt;
    public sealed record Picks(Point3d Pick0, Point3d Pick1) : ConnectAt;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record WireCutter {
    public sealed record Closed(IterableNE<Curve> Curves, Option<(double Depth, bool BothSides)> Depth) : WireCutter;
    public sealed record Open(Curve Curve, Vector3d TrimDirection, bool BothSides, Option<(double Depth, double TrimDepth, bool TrimBothSides)> Depth) : WireCutter;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SolidTopology {

    // --- [JOINS]

    public static IO<(Brep Face0, Brep Face1)> ExtendBrepFacesToConnect(Tolerances tolerances, BrepFace face0, BrepFace face1, ConnectAt at)
        => from answered in IO.lift(() => at.Switch(
            (Face0: face0, Face1: face1, Tolerances: tolerances),
            edges: static (state, edges) =>
                (state.Face0.Brep.Within(ComponentIndexType.BrepEdge, Seq(edges.Edge0)), state.Face1.Brep.Within(ComponentIndexType.BrepEdge, Seq(edges.Edge1)))
                    .Apply(static (_, _) => unit).As()
                    .Map(_ => (Accepted: Brep.ExtendBrepFacesToConnect(state.Face0, edges.Edge0, state.Face1, edges.Edge1, state.Tolerances.Absolute, state.Tolerances.Angle,
                        out Brep extended0, out Brep extended1), First: extended0, Second: extended1)),
            picks: static (state, picks) => (
                Accepted: Brep.ExtendBrepFacesToConnect(state.Face0, picks.Pick0, state.Face1, picks.Pick1, state.Tolerances.Absolute, state.Tolerances.Angle, out Brep extended0, out Brep extended1),
                First: extended0, Second: extended1)))
           from accepted in Products.Accepted(() => answered.Accepted)
           from first in Products.Of(() => answered.First)
           from second in Products.Of(() => answered.Second)
           select (first, second);

    // --- [SPLITS]

    public static IO<Seq<Grouped<Brep, ComponentIndex>>> SplitDisjointPieces(Brep brep)
        => IO.pure(brep).Bind(static held => NativeAvailable ? SplitNative(held) : SplitManaged(held));

    [SupportedOSPlatformGuard("macos")]
    private static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<Grouped<Brep, ComponentIndex>>> SplitNative(Brep brep)
        => Native.WithGeometry([brep], () => {
            using SimpleArrayGeometryPointer pieces = new();
            using SimpleArrayInt origins = new();
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_brep_split_disjoint((void*)Interop.NativeGeometryConstPointer(brep),
                (void*)pieces.NonConstPointer(), (void*)origins.NonConstPointer());
            return status.ToFin(nameof(SplitDisjointPieces), unit).Map(_ => {
                int[] faces = origins.ToArray();
                Seq<Brep> shapes = toSeq(pieces.ToNonConstArray().Cast<Brep>()).Strict();
                return shapes.Zip(shapes.Scan(0, static (offset, part) => offset + part.Faces.Count), (part, offset) =>
                    new Grouped<Brep, ComponentIndex>(part, toSeq(faces.AsSpan(offset, part.Faces.Count).ToArray()).Map(static face => new ComponentIndex(ComponentIndexType.BrepFace, face)).Strict()))
                    .Strict();
            });
        });

    private static IO<Seq<Grouped<Brep, ComponentIndex>>> SplitManaged(Brep brep)
        => Products.OnGeometry([brep], IO.lift(() => Adjacency.Dual.OfBrep(brep).ConnectedComponents()).Bind(components => components.Count < 2
            ? IO.pure(Seq<Grouped<Brep, ComponentIndex>>())
            : Products.Each(components.Map(faces => Products.Of(() => brep.DuplicateSubBrep(faces))))
                .Map(pieces => pieces.Zip(components, static (piece, faces) => new Grouped<Brep, ComponentIndex>(piece,
                    faces.Map(static face => new ComponentIndex(ComponentIndexType.BrepFace, face)).Strict())).Strict())));

    public static IO<(Seq<Brep> Pieces, Option<bool> ToleranceWasRaised)> Split(Tolerances tolerances, Brep brep, BrepCut cut)
        => cut.Switch(
            (Brep: brep, Tolerance: tolerances.Absolute),
            byBrep: static (at, cutter) => Products.Many(() => (at.Brep.Split(cutter.Cutter, at.Tolerance, out bool raised), Some(raised)), required: false),
            byBreps: static (at, cutters) => Products.Many(() => (at.Brep.Split(cutters.Cutters, at.Tolerance), Option<bool>.None), required: false),
            byCurves: static (at, cutters) => Products.Many(() => (at.Brep.Split(cutters.Cutters, at.Tolerance), Option<bool>.None), required: false),
            byProjection: static (at, cutters) => Products.Many(() => (at.Brep.Split(cutters.Cutters, cutters.Normal, cutters.PlanView, at.Tolerance), Option<bool>.None), required: false));

    public static IO<(Seq<Brep> Kept, Seq<Brep> CutAway)> WireCut(Tolerances tolerances, Brep brep, WireCutter cutter, Vector3d direction, bool splitKinkyFaces)
        => from cut in Products.Accepted(() => cutter.Switch(
            (Brep: brep, Direction: direction, Tolerance: tolerances.Absolute, SplitKinkyFaces: splitKinkyFaces),
            closed: static (at, closed) => (
                at.Brep.WireCut(
                    closed.Curves, at.Direction, Conversions.Unset(closed.Depth.Map(static depth => depth.Depth)), closed.Depth.Exists(static depth => depth.BothSides),
                    at.Tolerance, at.SplitKinkyFaces, out Brep[] kept, out Brep[] cutAway),
                (Kept: kept, CutAway: cutAway)),
            open: static (at, open) => (
                at.Brep.WireCut(
                    open.Curve, at.Direction, open.TrimDirection, Conversions.Unset(open.Depth.Map(static depth => depth.Depth)), Conversions.Unset(open.Depth.Map(static depth => depth.TrimDepth)),
                    open.BothSides, open.Depth.Exists(static depth => depth.TrimBothSides), at.Tolerance, at.SplitKinkyFaces, out Brep[] kept, out Brep[] cutAway),
                (Kept: kept, CutAway: cutAway))))
           from kept in Products.Many(() => cut.Kept, required: false)
           from cutAway in Products.Many(() => cut.CutAway, required: false)
           select (Kept: kept, CutAway: cutAway);
}
