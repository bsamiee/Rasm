using System.Runtime.Versioning;
using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record EdgeReplacement {
    public sealed record Line : EdgeReplacement;

    public sealed record ExtendSideEdges : EdgeReplacement;

    public sealed record Along(Curve Path) : EdgeReplacement;

    public Step<Brep> ReplaceEdge(Tolerances tolerances, Seq<int> edges) =>
        Switch(
            line: static _ => (Method: BrepReplaceEdgeMethod.Line, Guide: Option<Curve>.None),
            extendSideEdges: static _ => (Method: BrepReplaceEdgeMethod.ExtendSideEdges, Guide: Option<Curve>.None),
            along: static replacement => (Method: BrepReplaceEdgeMethod.Curve, Guide: Some(replacement.Path))) switch {
                var (method, guide) => Steps.Derived<Brep>(brep =>
                    from held in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges))
                    from replaced in Products.Of(() => brep.ReplaceEdge(held, method, guide.ValueUnsafe(), tolerances.Absolute))
                    select replaced),
            };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SolidEdits {

    // --- [FACES]

    public static Step<Brep> ReplaceSurface(Tolerances tolerances, int face, Surface surface, bool rebuildSharedEdges, bool rebuildVertices) =>
        Steps.Derived<Brep>(brep =>
            from held in IO.lift(() => brep.Within(ComponentIndexType.BrepFace, Seq(face)))
            from index in IO.lift(Conversions.Required(Conversions.Present(brep.AddSurface(surface))))
            from changed in Products.Accepted(() => brep.Faces[face].ChangeSurface(index))
            from rebuilt in Products.Accepted(() => brep.Faces[face].RebuildEdges(tolerances.Absolute, rebuildSharedEdges, rebuildVertices))
            select brep);

    [SupportedOSPlatform("macos27.0")]
    public static unsafe Step<Brep> MergeCylindricalFaces(Tolerances tolerances, int face0, int face1) =>
        Steps.Derived<Brep>(brep => NativeGeometry.Made<Brep>(brep, (source, made) =>
            NativeMethods.rasm_rhino_modeling_cylindrical_faces_merge(source, face0, face1, tolerances.Absolute, tolerances.Angle, made)));

    // --- [LOOPS]

    public static Step<Brep> RemoveHoles(Tolerances tolerances, Seq<int> loops) =>
        Steps.Derived<Brep>(brep =>
            from inner in IO.lift(() => brep.Within(loops.Map(static loop => new ComponentIndex(ComponentIndexType.BrepLoop, loop))).Bind(held =>
                Products.Each(held, (loop, element) => brep.Loops[loop.Index].LoopType switch {
                    BrepLoopType.Inner => Fin.Succ(loop),
                    var type => Fault.Of(RhinoReason.Mismatched, (Loop: loop, Type: type), element),
                })))
            from removed in Products.Of(() => brep.RemoveHoles(inner, tolerances.Absolute))
            select removed);

    // --- [EDGES]

    public static Step<Brep> JoinEdges(Tolerances tolerances, Seq<(int Edge0, int Edge1)> pairs) =>
        Steps.Derived<Brep>(brep =>
            from held in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, pairs.Bind(static pair => Seq(pair.Edge0, pair.Edge1))))
            from joined in pairs.TraverseM(pair => Products.Accepted(() => brep.JoinEdges(pair.Edge0, pair.Edge1, tolerances.Absolute, compact: false))).As()
            from compacted in IO.lift(brep.Compact)
            select brep);

    [SupportedOSPlatform("macos27.0")]
    public static unsafe Step<Brep> Combine(Tolerances tolerances, Seq<int> vertexMarks, Seq<int> edgeMarks) =>
        Steps.Derived<Brep>(brep => NativeGeometry.Made<Brep>(brep, (source, made) => {
            fixed (int* vertices = vertexMarks.AsSpan(), edges = edgeMarks.AsSpan())
                return NativeMethods.rasm_rhino_modeling_topology_combine(source, vertices, (nuint)vertexMarks.Count, edges, (nuint)edgeMarks.Count, tolerances.Absolute, made);
        }));
}
