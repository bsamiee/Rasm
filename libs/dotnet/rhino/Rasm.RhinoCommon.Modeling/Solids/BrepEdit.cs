using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BrepCurveSet { Edges = 0, Trims = 1, Both = 2 }

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record EdgeReplacement {
    public sealed record Line : EdgeReplacement;

    public sealed record ExtendSideEdges : EdgeReplacement;

    public sealed record Along(Curve Path) : EdgeReplacement;

    internal (BrepReplaceEdgeMethod Method, Curve? Guide) Lowered
        => this switch {
            Line => (BrepReplaceEdgeMethod.Line, null),
            ExtendSideEdges => (BrepReplaceEdgeMethod.ExtendSideEdges, null),
            Along { Path: var path } => (BrepReplaceEdgeMethod.Curve, path),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BrepEdit : GeometryEdit<Brep> {

    // --- [FACES]

    public sealed record ReplaceSurface(int Face, Surface Surface) : BrepEdit {
        public bool RebuildSharedEdges { get; init; } = true;

        public bool RebuildVertices { get; init; } = true;
    }

    public sealed record RebuildEdges(Seq<int> Faces) : BrepEdit {
        public bool RebuildSharedEdges { get; init; } = true;

        public bool RebuildVertices { get; init; } = true;
    }

    public sealed record SplitFace(int Face, Seq<Curve> Cutters) : BrepEdit;

    public sealed record DeleteFaces(Seq<int> Faces) : BrepEdit;

    public sealed record FlipFaces(Seq<int> Faces) : BrepEdit;

    public sealed record Shrink(Seq<int> Faces) : BrepEdit {
        public BrepFace.ShrinkDisableSide Keep { get; init; } = BrepFace.ShrinkDisableSide.ShrinkAllSides;
    }

    public sealed record ShrinkToEdge(int Face) : BrepEdit;

    public sealed record Untrim(Seq<int> Faces) : BrepEdit {
        public bool KeepHoles { get; init; }
    }

    public sealed record RefitTrim(int Face, int Edge, Seq<double> Knots) : BrepEdit {
        public int Degree { get; init; } = 3;

        public bool BezierSections { get; init; }

        public IO<Shapes<Brep>> Fitted(Conditions conditions, Brep brep)
            => Products.OnGeometry([brep], IO.lift(() => (brep.Within(ComponentIndexType.BrepFace, [Face]), brep.Within(ComponentIndexType.BrepEdge, [Edge])).Apply(static (_, _) => unit).As())
                .Bind(_ => IO.lift(() => (
                    Refit: brep.Faces[Face].RefitTrim(brep.Edges[Edge], Knots, Degree, BezierSections, conditions.Tolerances.Absolute, out Line deviation, out RefitTrimFailure failure),
                    Deviation: deviation,
                    Failure: failure)))
                .Bind(answered => Products.Maybe(() => answered.Refit)
                    .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(answered.Failure))))))
                    .Map(refit => new Shapes<Brep>(refit) {
                        Findings = Conversions.Present(answered.Deviation).Map(static Finding (line) => new Finding.Deviation(line.Length) { Between = line }).ToSeq(),
                    })));
    }

    public sealed record RemoveHoles : BrepEdit {
        public Option<Seq<int>> Loops { get; init; }
    }

    public sealed record RemoveSlits : BrepEdit;

    public sealed record RemoveFins : BrepEdit;

    public sealed record SplitKinks : BrepEdit {
        public bool Compact { get; init; } = true;
    }

    public sealed record SplitTangents : BrepEdit {
        public bool Aggressive { get; init; } = true;
    }

    public sealed record SplitClosed(int MinimumDegree) : BrepEdit;

    public sealed record SplitBipolar : BrepEdit;

    public sealed record MergeCoplanar : BrepEdit {
        public Seq<int> Faces { get; init; }
    }

    public sealed record MergeCylinders(int First, int Second) : BrepEdit;

    public sealed record PushPull(int Face, Transform By) : BrepEdit;

    public sealed record Straighten : BrepEdit;

    // --- [EDGES]

    public sealed record ReplaceEdges(Seq<int> Edges, EdgeReplacement By) : BrepEdit;

    public sealed record SplitEdge(int Edge, Seq<double> Parameters) : BrepEdit;

    public sealed record MergeEdges : BrepEdit {
        public Option<int> Edge { get; init; }
    }

    public sealed record JoinEdges(Seq<(int First, int Second)> Pairs) : BrepEdit;

    public sealed record JoinNaked : BrepEdit;

    public sealed record RemoveMicroEdges : BrepEdit;

    public sealed record Combine(Seq<int> Vertices, Seq<int> Edges) : BrepEdit {
        public bool Complete { get; init; } = true;
    }

    public sealed record CollapseEdge(int Edge) : BrepEdit {
        public Option<int> Vertex { get; init; }

        public bool CloseTrimGap { get; init; } = true;
    }

    public sealed record DisconnectEdge(int Edge) : BrepEdit;

    public sealed record Unnest(BrepCurveSet Curves) : BrepEdit {
        public bool SingleSegments { get; init; }
    }

    // --- [WHOLE]

    public sealed record Move(Seq<ComponentIndex> Components, Transform By) : BrepEdit {
        public Option<NodaTime.Duration> TimeLimit { get; init; }

        public bool MultipleThreads { get; init; } = true;
    }

    public sealed record Cap : BrepEdit;

    public sealed record Flip : BrepEdit;

    public sealed record Repair : BrepEdit;

    public sealed record Standardize : BrepEdit;

    public sealed record CullUnused : BrepEdit;

    public sealed record PrepareForBooleans : BrepEdit;

    public sealed record ChangeSeam(int Face, SurfaceDirection Direction, double At) : BrepEdit;

    // --- [STEPS]

    public override unsafe Step<Brep> Stepped(Conditions conditions)
        => this switch {
            ReplaceSurface { Face: var face, Surface: var surface } replace => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face])
                .Bind(_ => Conversions.Required(Conversions.Present(brep.AddSurface(surface))))
                .Bind(index => Fault.Unless(
                    brep.Faces[face].ChangeSurface(index) && brep.Faces[face].RebuildEdges(conditions.Tolerances.Absolute, replace.RebuildSharedEdges, replace.RebuildVertices),
                    RhinoReason.Declined, (Face: face, Surface: index)))
                .Map(_ => brep))),
            RebuildEdges { Faces: var faces } rebuild => Step.At<Brep>(ComponentIndexType.BrepFace, faces, (brep, held) =>
                held.ForAll(face => brep.Faces[face].RebuildEdges(conditions.Tolerances.Absolute, rebuild.RebuildSharedEdges, rebuild.RebuildVertices))),
            SplitFace { Face: var face, Cutters: var cutters } => Faced(face, (brep, held) => held.Split(cutters, conditions.Tolerances.Absolute)),
            DeleteFaces { Faces: var faces } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
                .Bind(held => Products.Of(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Except(held))))),
            FlipFaces { Faces: var faces } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces)
                .Map(held => held.Iter(face => brep.Faces[face].OrientationIsReversed ^= true))
                .Map(_ => brep))),
            Shrink { Faces: var faces, Keep: var keep } => Step.At<Brep>(ComponentIndexType.BrepFace, faces, (brep, held) => held.ForAll(face => brep.Faces[face].ShrinkFace(keep))),
            ShrinkToEdge { Face: var face } => Step.At<Brep>(ComponentIndexType.BrepFace, [face], (brep, _) => brep.Faces[face].ShrinkSurfaceToEdge()),
            Untrim { Faces: var faces, KeepHoles: true } => Folded(faces, static (brep, face) => brep.UntrimOuterLoop(face)),
            Untrim { Faces: var faces } => Folded(faces, (brep, face) => brep.UntrimFace(face, conditions.Tolerances.Absolute)),
            RefitTrim refit => Step.Then<Brep>(brep => refit.Fitted(conditions, brep).Bind(shapes => shapes.Only.Bind(fitted => Replaced(
                conditions.Tolerances.Absolute + shapes.Findings.Choose(static finding => finding is Finding.Deviation { Distance: var distance } ? Some(distance) : None).Fold(0d, double.Max),
                brep, refit.Face, fitted)))),
            RemoveHoles { Loops: var loops } => loops
                .Map(held => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepLoop, held)
                        .Bind(inner => Products.Each(inner, (loop, at) => brep.Loops[loop].LoopType switch {
                            BrepLoopType.Inner => Fin.Succ(new ComponentIndex(ComponentIndexType.BrepLoop, loop)),
                            var type => Fault.Of(RhinoReason.Mismatched, (Loop: loop, Type: type), at),
                        })))
                    .Bind(inner => Products.Of(() => brep.RemoveHoles(inner, conditions.Tolerances.Absolute)))))
                .IfNone(() => Step.Then<Brep>(brep => Products.Of(() => brep.RemoveHoles(conditions.Tolerances.Absolute)))),
            RemoveSlits => Step.Of<Brep>(static brep => brep.Faces.RemoveSlits()),
            RemoveFins => Step.Of<Brep>(static brep => brep.RemoveFins()),
            SplitKinks { Compact: var compact } => Step.Of<Brep>(brep => brep.Faces.SplitKinkyFaces(conditions.Tolerances.Angle, compact)),
            SplitTangents { Aggressive: var aggressive } => Step.Of<Brep>(brep => brep.Faces.SplitFacesAtTangents(aggressive)),
            SplitClosed { MinimumDegree: var degree } => Step.Of<Brep>(brep => brep.Faces.SplitClosedFaces(degree)),
            SplitBipolar => Step.Of<Brep>(static brep => brep.Faces.SplitBipolarFaces()),
            MergeCoplanar { Faces: [] } => Step.Of<Brep>(brep => brep.MergeCoplanarFaces(conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces: [var face] } => Step.At<Brep>(ComponentIndexType.BrepFace, [face], (brep, _) =>
                brep.MergeCoplanarFaces(face, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces: [var first, var second] } => Step.At<Brep>(ComponentIndexType.BrepFace, [first, second], (brep, _) =>
                brep.MergeCoplanarFaces(first, second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            MergeCoplanar { Faces.Count: var count } => Step.Then<Brep>(_ => IO.fail<Brep>(Fault.Of(RhinoReason.Mismatched, (nameof(MergeCoplanar), count)))),
            MergeCylinders { First: var first, Second: var second } => Step.At<Brep>(ComponentIndexType.BrepFace, [first, second], (brep, _) =>
                brep.MergeCylindricalFaces(first, second, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            PushPull { Face: var face, By: var by } => Faced(face, (brep, _) => brep.PushPullExtend(face, by, conditions.Tolerances.Absolute)),
            Straighten => Step.Then<Brep>(brep => IO.lift(() => Native.Geometry<Brep>(
                    this,
                    made => ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(brep), rasm_rhino_fit_kind.straighten, conditions.Tolerances.Absolute, (void**)made),
                    brep)
                .Found
                .Map(straightened => straightened.IfNone(brep)))),
            ReplaceEdges { Edges: var edges, By.Lowered: var by } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges))
                .Bind(held => Products.Of(() => brep.ReplaceEdge(held, by.Method, by.Guide, conditions.Tolerances.Absolute)))),
            SplitEdge { Edge: var edge, Parameters: var parameters } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [edge])
                    .Bind(_ => Fault.Unless(brep.Edges.SplitEdgeAtParameters(edge, parameters) > 0, RhinoReason.Declined, (edge, parameters.Count))))
                .Bind(_ => IO.lift(brep.Compact))
                .Map(_ => brep)),
            MergeEdges { Edge: var edge } => edge
                .Map(held => Step.At<Brep>(ComponentIndexType.BrepEdge, [held], (brep, _) => brep.Edges.MergeEdge(held, conditions.Tolerances.Angle) >= 0))
                .IfNone(() => Step.Count<Brep>(brep => brep.Edges.MergeAllEdges(conditions.Tolerances.Angle), static merged => merged >= 0)),
            JoinEdges { Pairs: var pairs } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, pairs.Bind(static pair => Seq(pair.First, pair.Second)))
                .Bind(_ => Products.Each(pairs, (pair, at) => Fault.Unless(brep.JoinEdges(pair.First, pair.Second, conditions.Tolerances.Absolute, compact: false), RhinoReason.Declined, pair, at))))
                .Bind(_ => IO.lift(brep.Compact))
                .Map(_ => brep)),
            JoinNaked => Step.Count<Brep>(brep => brep.JoinNakedEdges(conditions.Tolerances.Absolute), static joined => joined >= 0),
            RemoveMicroEdges => Step.Count<Brep>(brep => brep.Edges.RemoveNakedMicroEdges(conditions.Tolerances.Absolute, cleanUp: true), static removed => removed >= 0),
            Combine { Vertices: var vertices, Edges: var edges, Complete: var required } => Step.Then<Brep>(brep =>
                IO.lift(() => Fault.Unless(vertices.Count == brep.Vertices.Count && edges.Count == brep.Edges.Count, RhinoReason.Mismatched,
                        (Vertices: (vertices.Count, brep.Vertices.Count), Edges: (edges.Count, brep.Edges.Count))))
                    .Bind(_ => Applied(brep, new() {
                        kind = rasm_rhino_brep_edit_kind.combine,
                        data = new() { combine = new() { vertex_count = (nuint)vertices.Count, edge_count = (nuint)edges.Count, tolerance = conditions.Tolerances.Absolute } },
                    }, vertices, edges))
                    .Bind(applied => applied.Complete || !required
                        ? IO.pure(applied.Edited)
                        : IO.lift(applied.Edited.Dispose).Bind(_ => IO.fail<Brep>(Fault.Of(RhinoReason.Declined, (Vertices: vertices, Edges: edges)))))),
            CollapseEdge { Edge: var edge, Vertex: var vertex, CloseTrimGap: var close } => Step.Then<Brep>(brep =>
                IO.lift(() => (brep.Within(ComponentIndexType.BrepEdge, [edge]), brep.Within(ComponentIndexType.BrepVertex, vertex.ToSeq())).Apply(static (_, _) => unit).As())
                    .Bind(_ => Applied(brep, new() {
                        kind = rasm_rhino_brep_edit_kind.collapse_edge,
                        data = new() { collapse = new() { edge = edge, vertex = Conversions.Unset(vertex), close_trim_gap = close } },
                    }))
                    .Map(static applied => applied.Edited)),
            DisconnectEdge { Edge: var edge } => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, [edge]))
                .Bind(_ => Applied(brep, new() { kind = rasm_rhino_brep_edit_kind.disconnect_edge, data = new() { edge = edge } }))
                .Map(static applied => applied.Edited)),
            Unnest { Curves: var curves, SingleSegments: var single } => Step.Then<Brep>(brep => Applied(brep, new() {
                kind = rasm_rhino_brep_edit_kind.unnest,
                data = new() { unnest = new() { curves = (rasm_rhino_unnest_curves)curves, extract_single_segments = single } },
            })
                .Map(static applied => applied.Edited)),
            Move { Components: var components, By: var by, TimeLimit: var limit, MultipleThreads: var threads } => Step.Then<Brep>(brep =>
                IO.lift(() => brep.Within(components))
                    .Bind(held => Products.Accepted(() => brep.TransformComponent(held, by, conditions.Tolerances.Absolute, limit.Map(static span => span.TotalSeconds).IfNone(0d), threads)))
                    .Map(_ => brep)),
            Cap => Step.Then<Brep>(brep => Products.Of(() => brep.CapPlanarHoles(conditions.Tolerances.Absolute))),
            Flip => Step.Write<Brep>(static brep => IO.lift(brep.Flip)),
            Repair => Step.Of<Brep>(brep => brep.Repair(conditions.Tolerances.Absolute)),
            Standardize => Step.Write<Brep>(static brep => IO.lift(brep.Standardize).Bind(_ => IO.lift(brep.Compact))),
            CullUnused => Step.Of<Brep>(static brep =>
                brep.CullUnusedFaces() && brep.CullUnusedLoops() && brep.CullUnusedTrims() && brep.CullUnusedEdges()
                && brep.CullUnusedVertices() && brep.CullUnused3dCurves() && brep.CullUnused2dCurves() && brep.CullUnusedSurfaces()),
            PrepareForBooleans => Step.Of<Brep>(brep => brep.PrepareForBooleans(conditions.Tolerances.Angle)),
            ChangeSeam { Face: var face, Direction.Index: var direction, At: var at } =>
                Faced(face, (_, held) => Brep.ChangeSeam(held, direction, at, conditions.Tolerances.Absolute)),
        };

    private static Step<Brep> Faced(int face, Func<Brep, BrepFace, Brep?> made)
        => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, [face])).Bind(_ => Products.Of(() => made(brep, brep.Faces[face]))));

    private static IO<Brep> Replaced(double tolerance, Brep brep, int face, Brep fitted)
        => brep.Faces.Count switch {
            1 => IO.pure(fitted),
            _ => Products.Acquired(IO.pure(fitted))
                .Bind(held => Products.Transfer(() => brep.DuplicateSubBrep(Enumerable.Range(0, brep.Faces.Count).Where(other => other != face)), rest =>
                    IO.lift(() => rest.Append(held)).Bind(_ => IO.lift(() => rest.JoinNakedEdges(tolerance))).Map(_ => rest)))
                .Bracket(),
        };

    private static Step<Brep> Folded(Seq<int> faces, Func<Brep, int, Brep?> made)
        => Step.Then<Brep>(brep => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, faces))
            .Bind(held => EditStage.Geometry<Brep>().Apply(brep, held.Map(face => Step.Then<Brep>(current => Products.Of(() => made(current, face)))).Strict())));

    // --- [NATIVE]

    private static unsafe IO<(Brep Edited, bool Complete)> Applied(Brep brep, rasm_rhino_brep_edit edit, Seq<int> vertices = default, Seq<int> edges = default)
        => from complete in IO.lift(static () => new StrongBox<bool>(value: true))
           from edited in IO.lift(() => Native.Geometry<Brep>(edit.kind, made => {
               fixed (int* vertexMarks = vertices.AsSpan(), edgeMarks = edges.AsSpan())
               fixed (bool* all = &complete.Value) {
                   rasm_rhino_brep_edit pinned = edit.kind is rasm_rhino_brep_edit_kind.combine
                       ? edit with { data = new() { combine = edit.data.combine with { vertex_marks = vertexMarks, edge_marks = edgeMarks } } }
                       : edit;
                   return ModelingNative.rasm_rhino_brep_edit_apply((void*)Interop.NativeGeometryConstPointer(brep), &pinned, (void**)made, all);
               }
           }, brep))
           select (Edited: edited, Complete: complete.Value);
}
