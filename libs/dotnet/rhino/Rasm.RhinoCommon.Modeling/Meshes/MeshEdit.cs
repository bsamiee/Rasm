using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Rhino.Geometry.MeshRefinements;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshBoundary(Seq<int> Vertices, Polyline Outline) {
    public bool IsClosed => Outline.IsClosed;

    public double Length => Outline.Length;

    public static IO<Seq<MeshBoundary>> Of(Mesh mesh) => Operations.Detached(Seq(mesh), static held => IO.lift(() => Traced(held[0])));

    internal static Seq<MeshBoundary> Traced(Mesh mesh) {
        bool[] naked = mesh.GetNakedEdgePointStatus() ?? [];
        FrozenDictionary<Point3f, int> vertices = Enumerable.Range(0, naked.Length).Where(vertex => naked[vertex])
            .Select(vertex => (At: mesh.Vertices[vertex], Vertex: vertex)).DistinctBy(static row => row.At)
            .ToFrozenDictionary(static row => row.At, static row => row.Vertex);
        return Conversions.Rows(mesh.GetNakedEdges())
            .Map(outline => new MeshBoundary(toSeq(outline).Choose(point => vertices.TryGetValue((Point3f)point, out int vertex) ? Some(vertex) : None).Strict(), outline))
            .Filter(static boundary => boundary.Vertices.Count == boundary.Outline.Count).Strict();
    }

    internal bool Passes(Mesh mesh, int edge) {
        IndexPair ends = mesh.TopologyEdges.GetTopologyVertices(edge);
        Seq<int> places = Vertices.Map(mesh.TopologyVertices.TopologyVertexIndex).Strict();
        return places.Zip(places.Tail).Exists(side => (side.First == ends.I && side.Second == ends.J) || (side.First == ends.J && side.Second == ends.I));
    }

    internal Option<Seq<MeshFace>> Filled(Mesh mesh) {
        int start = mesh.TopologyVertices.TopologyVertexIndex(Vertices[0]);
        int end = mesh.TopologyVertices.TopologyVertexIndex(Vertices[1]);
        return from triangles in Optional(Outline.TriangulateClosedPolyline())
               let corners = toSeq(triangles).Map(face => Seq(face.A, face.B, face.C).Map(corner => corner % (Outline.Count - 1)).Strict()).Strict()
               from first in corners.Find(static triangle => Follows(triangle, 0, 1) || Follows(triangle, 1, 0))
               from beside in toSeq(mesh.TopologyEdges.GetConnectedFaces(mesh.TopologyEdges.GetEdgeIndex(start, end))).Head
               let turned = Follows(first, 0, 1) == Follows(toSeq(mesh.TopologyVertices.IndicesFromFace(beside)), start, end)
               select corners.Map(triangle => turned
                   ? new MeshFace(Vertices[triangle[0]], Vertices[triangle[2]], Vertices[triangle[1]])
                   : new MeshFace(Vertices[triangle[0]], Vertices[triangle[1]], Vertices[triangle[2]])).Strict();
    }

    private static bool Follows(Seq<int> corners, int start, int end) => Enumerable.Range(0, corners.Count).Any(at => corners[at] == start && corners[(at + 1) % corners.Count] == end);
}

public sealed record MeshSelection(ComponentIndex Next, Seq<int> Chosen = default) {
    public bool Iterative { get; init; }

    public IO<Seq<int>> Extended(Mesh mesh) {
        return Calls.OnGeometry([mesh], IO.lift(() => Next.ComponentIndexType switch {
            ComponentIndexType.MeshFace => Grown(mesh.ExtendSelectionByFaceLoop),
            ComponentIndexType.MeshTopologyEdge => Grown(mesh.ExtendSelectionByEdgeRidge),
            var kind => Fault.Of(RhinoReason.Mismatched, kind),
        }));

        Fin<Seq<int>> Grown(Func<int[], int, bool, int[]> grow)
            => mesh.Within(Next.ComponentIndexType, Chosen.Add(Next.Index)).Map(_ => Conversions.Rows(grow([.. Chosen], Next.Index, Iterative)));
    }
}

public enum QuadSplit { Default, ShortDiagonal, LongDiagonal, MinimumArea, MaximumArea, MinimumNormalAngle, MaximumNormalAngle }

public closed record MeshEdit : GeometryEdit<Mesh> {

    // --- [CLEANING]

    public static MeshEdit CullUnusedVertices { get; } = new Plain(nameof(CullUnusedVertices), static mesh => mesh.Vertices.CullUnused());
    public static MeshEdit CullDegenerateFaces { get; } = new Plain(nameof(CullDegenerateFaces), static mesh => mesh.Faces.CullDegenerateFaces());
    public static MeshEdit CullZeroAreaFaces { get; } = new Plain(nameof(CullZeroAreaFaces), static mesh => {
        int repaired = 0;
        int removed = mesh.Faces.RemoveZeroAreaFaces(ref repaired);
        return removed < 0 ? removed : removed + repaired;
    });
    public static MeshEdit CullDuplicateFaces { get; } = new Plain(nameof(CullDuplicateFaces), static mesh => Dropped(mesh.Faces.ExtractDuplicateFaces()));
    public static MeshEdit CullHangingFaces { get; } = new Plain(nameof(CullHangingFaces), static mesh => Dropped(mesh.ExtractNonManifoldEdges(selective: true)));
    public static MeshEdit FaceOutward { get; } = new Plain(nameof(FaceOutward), static mesh => Outward(mesh).Return(0L));
    public static MeshEdit UnifyNormals { get; } = new Plain(nameof(UnifyNormals), static mesh => mesh.UnifyNormals());
    public static MeshEdit ComputeNormals { get; } = new Plain(nameof(ComputeNormals), static mesh =>
        mesh.FaceNormals.ComputeFaceNormals() && mesh.Normals.ComputeNormals() ? mesh.Normals.Count : -1);

    private sealed record Plain(string Name, Func<Mesh, long> Change) : MeshEdit {
        public override string ToString() => Name;
    }

    // --- [SEAMS]

    public sealed record Weld(double Angle) : MeshEdit { public bool KeepSurfaceParameters { get; init; } }

    public sealed record WeldEdges(Seq<int> Edges) : MeshEdit;

    public sealed record Unweld(double Angle) : MeshEdit { public bool ModifyNormals { get; init; } = true; }

    public sealed record UnweldAt(Seq<ComponentIndex> Components) : MeshEdit {
        public bool ModifyNormals { get; init; } = true;

        internal Fin<Unit> Applied(Mesh mesh)
            => mesh.Within(Components).Bind(held => {
                int[] at = [.. held.Map(static component => component.Index)];
                return held.Map(static component => component.ComponentIndexType).Distinct().Strict() switch {
                    [ComponentIndexType.MeshTopologyEdge] => Fault.Unless(mesh.UnweldEdge(at, ModifyNormals), RhinoReason.Declined, this),
                    [ComponentIndexType.MeshTopologyVertex] =>
                        Fault.Unless(UnweldTopologyVertices(owner: null, Interop.NativeGeometryNonConstPointer(mesh), at.Length, at, ModifyNormals), RhinoReason.Declined, this),
                    _ => Fault.Of(RhinoReason.Mismatched, Components),
                };
            });
    }

    public sealed record CombineIdentical : MeshEdit {
        public bool IgnoreNormals { get; init; }
        public bool IgnoreAttributes { get; init; }
    }

    public sealed record Align(double Distance) : MeshEdit {
        public bool OnlyNaked { get; init; }
        public bool Average { get; init; }
        public Seq<int> Vertices { get; init; }
    }

    public sealed record MoveVertices(params Seq<(ComponentIndex At, ControlChange Change)> Changes) : MeshEdit {
        public bool UpdateNormals { get; init; } = true;

        internal IO<Unit> Applied(Mesh mesh)
            => from vertices in IO.lift(() => Corners(mesh, Changes.Map(static row => row.At)))
               let targets = vertices.Zip(Changes, (vertex, row) => vertex.ComponentIndexType is ComponentIndexType.MeshVertex
                   ? Seq((At: vertex.Index, row.Change))
                   : toSeq(mesh.TopologyVertices.MeshVertexIndices(vertex.Index)).Map(at => (At: at, row.Change))).Flatten().Strict()
               from moved in ControlChange.Moved(targets, at => mesh.Vertices.Point3dAt(at),
                   (at, point) => Fault.Unless(mesh.Vertices.SetVertex(at, point.X, point.Y, point.Z, UpdateNormals), RhinoReason.Declined, at))
               select unit;
    }

    // --- [REPAIR]

    public sealed record Rebuild : MeshEdit {
        public bool PreserveTexture { get; init; } = true;
        public bool PreserveColors { get; init; } = true;
    }

    public sealed record HealNaked(double Distance) : MeshEdit;

    public sealed record MatchEdges(double Distance) : MeshEdit { public bool Ratchet { get; init; } }

    [Description("Without edges or a length every rim closes, the outer one of a sheet as well. A hole no polygon spans stays open, as MeshBoundary shows")]
    public sealed record FillHoles : MeshEdit {
        public Seq<int> Edges { get; init; }
        public Option<double> Longest { get; init; }

        internal IO<Unit> Applied(Conditions conditions, Mesh mesh)
            => from valid in IO.lift(() => (mesh.Within(ComponentIndexType.MeshTopologyEdge, Edges),
                       Fault.Unless(Longest.ForAll(static length => length is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Longest))
                   .Apply(static (_, _) => unit).As())
               from holes in IO.lift(() => Chosen(mesh))
               from token in cancelToken
               from patches in holes.Map((hole, index) => (Hole: hole, Index: index))
                   .MapM(row => conditions.Report((row.Index + 1d) / holes.Count, token).Map(_ => row.Hole.Filled(mesh)))
               from faces in IO.lift(Edges.IsEmpty ? patches.Somes().Flatten().Strict()
                   : Calls.Each(patches, (patch, index) => patch.ToFin(Fault.Of(RhinoReason.Declined, Edges, index))).Map(static rows => rows.Flatten().Strict()))
               from filled in IO.lift(Fault.Unless(holes.IsEmpty || !faces.IsEmpty, RhinoReason.Declined, holes.Count))
               from added in IO.lift(() => mesh.Faces.AddFaces(faces))
               from faced in Calls.Accepted(() => faces.IsEmpty || mesh.FaceNormals.ComputeFaceNormals())
               select unit;

        private Fin<Seq<MeshBoundary>> Chosen(Mesh mesh) {
            Seq<MeshBoundary> holes = MeshBoundary.Traced(mesh).Filter(hole => hole.IsClosed && Longest.ForAll(length => hole.Length <= length)).Strict();
            return Edges.IsEmpty ? holes : Calls.Each(Edges, (edge, index) => holes.Find(hole => hole.Passes(mesh, edge)).ToFin(Fault.Of(RhinoReason.Missing, edge, index)))
                .Map(static found => found.Distinct().Strict());
        }
    }

    public sealed record CullShells(double Diameter) : MeshEdit {
        public int Faces { get; init; }

        internal IO<Mesh> Applied(Mesh mesh)
            => (from valid in IO.lift(Fault.Unless(Diameter is >= 0d and < double.PositiveInfinity && Faces >= 0, RhinoReason.OutOfRange, this))
                from shells in Scopes.Acquired(Calls.Many(() => mesh.SplitDisjointPieces()))
                let kept = shells.Filter(shell => shell.Faces.Count >= Faces && shell.GetBoundingBox(accurate: false).Diagonal.Length >= Diameter).Strict()
                from present in IO.lift(Fault.Unless(!kept.IsEmpty, RhinoReason.Missing, this))
                from joined in kept.Count == shells.Count ? IO.pure(mesh) : MeshCombination.Appended(kept)
                select joined).Bracket();
    }

    [Description("Three vertices, a vertex and an edge, or two edges")]
    public sealed record Patch(params Seq<ComponentIndex> Components) : MeshEdit;

    public sealed record Flip : MeshEdit {
        public bool VertexNormals { get; init; } = true;
        public bool FaceNormals { get; init; } = true;
        public bool Winding { get; init; } = true;
        public bool NgonBoundaries { get; init; } = true;
    }

    // --- [FACES]

    public sealed record DeleteFaces(Seq<int> Faces) : MeshEdit { public bool Compact { get; init; } = true; }

    public sealed record KeepFaces(Seq<int> Faces) : MeshEdit;

    public sealed record MergeCoplanar : MeshEdit {
        public Option<double> Distance { get; init; }
        public Option<double> Angle { get; init; }
    }

    public sealed record Triangulate : MeshEdit {
        public QuadSplit Split { get; init; } = QuadSplit.Default;
        public Option<double> PlanarTolerance { get; init; }
        public Option<double> AngleTolerance { get; init; }
    }

    public sealed record Quadrangulate(double Angle, double DiagonalRatio) : MeshEdit;

    public sealed record AddNgons(int MinimumSides, int MinimumFaces) : MeshEdit { public bool AllowHoles { get; init; } }

    public sealed record RemoveNgons : MeshEdit {
        public bool InvalidOnly { get; init; }
        public Seq<int> Ngons { get; init; }
    }

    public sealed record Subdivide : MeshEdit { public Seq<int> Faces { get; init; } }

    // --- [TOPOLOGY]

    public sealed record CollapseFaces : MeshEdit {
        public Option<double> EdgesBelow { get; init; }
        public Option<double> EdgesAbove { get; init; }
        public Option<Interval> Areas { get; init; }
        public Option<double> AspectRatiosBelow { get; init; }

        internal Fin<Unit> Applied(Mesh mesh)
            => Seq(
                EdgesBelow.Map<Func<int>>(length => () => mesh.CollapseFacesByEdgeLength(bGreaterThan: false, length)),
                EdgesAbove.Map<Func<int>>(length => () => mesh.CollapseFacesByEdgeLength(bGreaterThan: true, length)),
                Areas.Map<Func<int>>(areas => () => mesh.CollapseFacesByArea(areas.Max, areas.Min)),
                AspectRatiosBelow.Map<Func<int>>(ratio => () => mesh.CollapseFacesByByAspectRatio(ratio))).Somes().Strict() switch {
                    [] => Fault.Of(RhinoReason.Missing, nameof(CollapseFaces)),
                    var passes => passes.FoldM(unit, (_, collapse) => Fault.Unless(collapse() >= 0, RhinoReason.Declined, this)).As(),
                };
    }

    public sealed record Collapse(ComponentIndex At) : MeshEdit { public Option<int> Into { get; init; } }

    public sealed record SwapEdge(int Edge) : MeshEdit;

    public sealed record MergeFaces(int Edge) : MeshEdit;

    public sealed record SplitEdge(int Edge, Seq<double> At) : MeshEdit;

    public sealed record SplitAtPoint(int Edge, Point3d Point) : MeshEdit;

    // --- [SHAPE]

    public sealed record Refine(int Level) : MeshEdit {
        public Option<LoopFormula> Loop { get; init; }
        public CreaseEdges NakedEdges { get; init; } = CreaseEdges.Auto;

        public IO<(Mesh Mesh, Seq<int> Vertices)> Tracked(Mesh mesh) => Operations.Detached(Seq(mesh), held => MeshRefinement.Refined(held[0], this, track: true));
    }

    public sealed record Reduce(int Faces) : MeshEdit {
        public bool AllowDistortion { get; init; }
        public int Accuracy { get; init; } = 10;
        public bool NormalizeSize { get; init; }
        public Seq<int> FaceTags { get; init; }
        public Seq<ComponentIndex> Locked { get; init; }

        public IO<(Mesh Mesh, Seq<int> FaceTags, Option<string> Message)> Tagged(Conditions conditions, Mesh subject)
            => Operations.Detached(Seq(subject), held => EditSequence<Mesh>.Stage.Apply(held[0], mesh => Applied(conditions, mesh)))
                .Map(static made => (made.Value, toSeq(made.Result.FaceTags).Strict(), Conversions.Present(made.Result.Error)));

        internal IO<ReduceMeshParameters> Applied(Conditions conditions, Mesh mesh)
            => from valid in IO.lift(Fault.Unless(Faces > 0 && Accuracy is >= 1 and <= 10, RhinoReason.OutOfRange, (Faces, Accuracy)))
               from aligned in IO.lift(() => Fault.Unless(FaceTags.IsEmpty || FaceTags.Count == mesh.Faces.Count, RhinoReason.Mismatched, (FaceTags.Count, mesh.Faces.Count)))
               from held in IO.lift(() => Corners(mesh, Locked))
               from token in cancelToken
               let parameters = new ReduceMeshParameters {
                   DesiredPolygonCount = Faces,
                   AllowDistortion = AllowDistortion,
                   Accuracy = Accuracy,
                   NormalizeMeshSize = NormalizeSize,
                   FaceTags = [.. FaceTags],
                   LockedComponents = [.. held],
                   CancelToken = token,
                   ProgressReporter = conditions.Progress.ValueUnsafe(),
               }
               from reduced in IO.lift(() => mesh.Reduce(parameters))
               from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(reduced, RhinoReason.Declined, nameof(Mesh.Reduce),
                   inner: Conversions.Present(parameters.Error).Map(static report => Error.New(report))))
               select parameters;
    }

    public sealed record Displace(Relief Relief) : MeshEdit;

    public sealed record SoftenEdges(double Radius) : MeshEdit {
        public bool Chamfer { get; init; }
        public bool Faceted { get; init; }
        public bool Force { get; init; }
        public Option<double> Angle { get; init; }
    }

    public sealed record ShutLines(Seq<ShutLiningCurveInfo> Curves) : MeshEdit { public bool Faceted { get; init; } }

    // --- [ATTRIBUTES]

    public sealed record Texture(TextureMapping Mapping) : MeshEdit {
        public Transform Xform { get; init; } = Transform.Identity;
        public bool Lazy { get; init; }
        public bool SeamCheck { get; init; }
    }

    public sealed record ColorsFrom(RhinoDoc Document, Bitmap Image, TextureMapping Mapping) : MeshEdit {
        public Transform Xform { get; init; } = Transform.Identity;
    }

    public sealed record CompleteAttributes : MeshEdit {
        public bool Normals { get; init; } = true;
        public bool TextureCoordinates { get; init; }
        public Option<Color> Colors { get; init; }
        public bool PrincipalCurvatures { get; init; }
        public int CachedTextureCoordinates { get; init; }
    }

    public sealed record Partition(int Vertices, int Triangles) : MeshEdit;

    // --- [APPLICATION]

    internal override bool SelfContained => this is not (MoveVertices or Displace or ShutLines or Texture or ColorsFrom);

    public override unsafe Step<Mesh> Stepped(Conditions conditions)
        => this switch {
            MoveVertices move => Step.Write<Mesh>(move.Applied),
            Weld weld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(weld.Angle, weld.KeepSurfaceParameters))),
            WeldEdges weld => Step.Then<Mesh>(mesh => IO.lift(() => Fault.Unless(!weld.Edges.IsEmpty, RhinoReason.Missing, nameof(WeldEdges))
                .Bind(_ => mesh.Within(ComponentIndexType.MeshTopologyEdge, weld.Edges)).Bind(held => {
                    fixed (int* first = held.AsSpan())
                        return Edited(mesh, rhino_mesh_edit_kind.weld_edges, new() { weld = new() { edges = first, count = (nuint)held.Count } });
                }))),
            Unweld unweld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(unweld.Angle, unweld.ModifyNormals))),
            UnweldAt unweld => Step.Write<Mesh>(mesh => IO.lift(() => unweld.Applied(mesh))),
            CombineIdentical combine => Step.Write<Mesh>(mesh => IO.lift(() => ignore(mesh.Vertices.CombineIdentical(combine.IgnoreNormals, combine.IgnoreAttributes)))),
            Align { Vertices.IsEmpty: true } align => Counted(mesh => mesh.Vertices.Align(align.Distance, align.OnlyNaked, align.Average)),
            Align align => Step.At<Mesh>(ComponentIndexType.MeshVertex, align.Vertices, (mesh, held) => {
                bool[] mask = Mask(mesh.Vertices.Count, held);
                return mesh.Vertices.Align(align.Distance, align.Average,
                    align.OnlyNaked ? mask.Zip(mesh.GetNakedEdgePointStatus(), static (chosen, naked) => chosen && naked) : mask) >= 0;
            }),
            Rebuild rebuild => Modified(mesh => Mesh.RebuildMesh(mesh, rebuild.PreserveTexture, rebuild.PreserveColors)),
            HealNaked heal => Step.Of<Mesh>(mesh => mesh.HealNakedEdges(heal.Distance)),
            MatchEdges match => Step.Of<Mesh>(mesh => mesh.MatchEdges(match.Distance, match.Ratchet)),
            FillHoles { Edges.IsEmpty: true, Longest.IsNone: true } => Step.Of<Mesh>(static mesh => mesh.IsClosed || mesh.FillHoles()),
            FillHoles fill => Step.Write<Mesh>(mesh => fill.Applied(conditions, mesh)),
            CullShells cull => Step.Then<Mesh>(cull.Applied),
            Patch patch => Step.Write<Mesh>(mesh => IO.lift(() => Corners(mesh, patch.Components, edges: patch.Components.Count is 2)).Bind(held => Calls.Accepted(() => mesh.PatchSingleFace(held)))),
            Plain plain => Counted(plain.Change),
            Flip flip => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Flip(flip.VertexNormals, flip.FaceNormals, flip.Winding, flip.NgonBoundaries))),
            DeleteFaces delete => Step.At<Mesh>(ComponentIndexType.MeshFace, delete.Faces, (mesh, held) => {
                int[] faces = [.. held.Distinct()];
                return mesh.Faces.DeleteFaces(faces, delete.Compact) == faces.Length;
            }),
            KeepFaces keep => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshFace, keep.Faces))
                .Bind(held => Calls.Of(() => Mesh.CreateFromFilteredFaceList(mesh, Mask(mesh.Faces.Count, held))))),
            MergeCoplanar merge => Step.Write<Mesh>(mesh => IO.lift(() =>
                ignore(mesh.MergeAllCoplanarFaces(merge.Distance.IfNone(conditions.Tolerances.Absolute), merge.Angle.IfNone(conditions.Tolerances.Angle))))),
            Triangulate split => Counted(mesh =>
                mesh.Faces.ConvertNonPlanarQuadsToTriangles(Conversions.Unset(split.PlanarTolerance), Conversions.Unset(split.AngleTolerance), (int)split.Split)),
            Quadrangulate quads => Step.Of<Mesh>(mesh => mesh.Faces.ConvertTrianglesToQuads(quads.Angle, quads.DiagonalRatio)),
            AddNgons ngons => Counted(mesh =>
                mesh.Ngons.AddPlanarNgons(conditions.Tolerances.Absolute, ngons.MinimumSides, ngons.MinimumFaces, ngons.AllowHoles)),
            RemoveNgons { InvalidOnly: false, Ngons.IsEmpty: true } => Counted(static mesh => mesh.Ngons.RemoveAllNgons()),
            RemoveNgons remove => Step.At<Mesh>(ComponentIndexType.MeshNgon, remove.Ngons, (mesh, held) => {
                Seq<int> candidates = held.IsEmpty ? toSeq(Enumerable.Range(0, mesh.Ngons.Count)) : toSeq(held.Distinct());
                Seq<int> selected = remove.InvalidOnly ? candidates.Filter(index => mesh.Ngons.IsValid(index) is 0u).Strict() : candidates;
                return mesh.Ngons.RemoveNgons(selected) == selected.Count;
            }),
            Subdivide { Faces.IsEmpty: true } => Step.Of<Mesh>(static mesh => mesh.Subdivide()),
            Subdivide subdivide => Step.At<Mesh>(ComponentIndexType.MeshFace, subdivide.Faces, static (mesh, held) => mesh.Subdivide(held)),
            CollapseFaces collapse => Step.Write<Mesh>(mesh => IO.lift(() => collapse.Applied(mesh))),
            Collapse { At.ComponentIndexType: ComponentIndexType.MeshTopologyVertex } collapse => Step.Then<Mesh>(mesh => IO.lift(() =>
                mesh.Within(ComponentIndexType.MeshTopologyVertex, collapse.At.Index.Cons(collapse.Into.ToSeq()))
                    .Bind(_ => Edited(mesh, rhino_mesh_edit_kind.collapse_vertex, new() { vertex = new() { vertex = collapse.At.Index, into = Conversions.Unset(collapse.Into) } })))),
            Collapse { Into.IsSome: true } collapse => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.Unsupported, collapse))),
            Collapse { At.ComponentIndexType: ComponentIndexType.MeshFace } collapse => Step.Then<Mesh>(mesh => IO.lift(() =>
                mesh.Within(ComponentIndexType.MeshFace, [collapse.At.Index]).Bind(_ => Edited(mesh, rhino_mesh_edit_kind.collapse_face, new() { face = collapse.At.Index })))),
            Collapse collapse => Step.Write<Mesh>(mesh => IO.lift(() => Fault.Unless(collapse.At.ComponentIndexType is ComponentIndexType.MeshTopologyEdge, RhinoReason.Mismatched, collapse.At)
                .Bind(_ => mesh.Within(Seq(collapse.At)))).Bind(held => Calls.Accepted(() => mesh.TopologyEdges.CollapseEdge(held[0].Index)))),
            SwapEdge swap => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [swap.Edge], static (mesh, held) =>
                mesh.TopologyEdges.IsSwappableEdge(held[0]) && mesh.TopologyEdges.SwapEdge(held[0])),
            MergeFaces merge => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [merge.Edge], static (mesh, held) => mesh.Faces.MergeAdjacentFaces(held[0])),
            SplitAtPoint { Point.IsValid: false } split => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.Invalid, split.Point))),
            SplitAtPoint split => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [split.Edge], (mesh, held) => mesh.TopologyEdges.SplitEdge(held[0], split.Point)),
            SplitEdge split => Step.Then<Mesh>(mesh =>
                from valid in IO.lift(Fault.Unless(!split.At.IsEmpty, RhinoReason.OutOfRange, (split.Edge, split.At.Count)))
                from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, [split.Edge]))
                from positions in IO.lift(Calls.Each(split.At, static (at, index) => Fault.Unless(at is >= 0d and <= 1d, RhinoReason.OutOfRange, at, index).Map(_ => at)))
                from made in positions.Count is 1
                    ? Calls.Accepted(() => mesh.TopologyEdges.SplitEdge(held[0], positions[0])).Map(_ => mesh)
                    : IO.lift(() => {
                        fixed (double* at = positions.AsSpan())
                            return Edited(mesh, rhino_mesh_edit_kind.split_edge, new() {
                                split = new() { parameters = at, count = (nuint)positions.Count, edge = held[0] },
                            });
                    })
                select made),
            Refine refine => Step.Then<Mesh>(mesh => MeshRefinement.Refined(mesh, refine, track: false).Map(static made => made.Mesh)),
            Reduce reduce => Step.Write<Mesh>(mesh => reduce.Applied(conditions, mesh).Map(static _ => unit)),
            Displace { Relief: MeshDisplacementInfo texture } => Modified(mesh => mesh.WithDisplacement(texture)),
            Displace displace => Step.Write<Mesh>(displace.Relief.Raise),
            SoftenEdges soften => Modified(mesh => mesh.WithEdgeSoftening(soften.Radius, soften.Chamfer, soften.Faceted, soften.Force,
                RhinoMath.ToDegrees(soften.Angle.IfNone(conditions.Tolerances.Angle)))),
            ShutLines shut => Modified(mesh => mesh.WithShutLining(shut.Faceted, conditions.Tolerances.Absolute, shut.Curves)),
            Texture texture => Step.Write<Mesh>(mesh => IO.lift(() => mesh.SetTextureCoordinates(texture.Mapping, texture.Xform, texture.Lazy, texture.SeamCheck))),
            ColorsFrom colors => Step.Of<Mesh>(mesh => mesh.CreateVertexColorsFromBitmap(colors.Document, colors.Mapping, colors.Xform, colors.Image)),
            CompleteAttributes complete => Step.Then<Mesh>(mesh => IO.lift(() => Edited(mesh, rhino_mesh_edit_kind.fill_attributes, new() {
                fill = new() {
                    attributes = (complete.Normals ? rhino_mesh_attribute_flags.normals : rhino_mesh_attribute_flags.none)
                        | (complete.TextureCoordinates ? rhino_mesh_attribute_flags.texture_coordinates : rhino_mesh_attribute_flags.none)
                        | (complete.Colors.IsSome ? rhino_mesh_attribute_flags.colors : rhino_mesh_attribute_flags.none)
                        | (complete.PrincipalCurvatures ? rhino_mesh_attribute_flags.curvatures : rhino_mesh_attribute_flags.none),
                    cached_texture_coordinates = complete.CachedTextureCoordinates,
                    color = Native.Argb(Conversions.Unset(complete.Colors)),
                },
            }))),
            Partition { Vertices: <= 0 } or Partition { Triangles: <= 0 } => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.OutOfRange, this))),
            Partition partition => Step.Of<Mesh>(mesh => mesh.CreatePartitions(partition.Vertices, partition.Triangles)),
        };

    private static Step<Mesh> Counted(Func<Mesh, long> change) => Step.Count(change, static count => count >= 0);

    internal static Unit Outward(Mesh mesh)
        => Conversions.Present(mesh.SolidOrientation() < 0, mesh)
            .Iter(static inward => inward.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true));

    private static Fin<Seq<ComponentIndex>> Corners(Mesh mesh, Seq<ComponentIndex> corners, bool edges = false)
        => Calls.Each(corners, (corner, index) => Fault.Ensure(corner,
            held => held.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex
                || (edges && held.ComponentIndexType is ComponentIndexType.MeshTopologyEdge), RhinoReason.Mismatched, index)).Bind(held => mesh.Within(held));

    private static long Dropped(Mesh? extracted) {
        using (extracted) return extracted?.Faces.Count ?? 0L;
    }

    private static bool[] Mask(int count, Seq<int> held) => [.. Enumerable.Range(0, count).Select(toHashSet(held).Contains)];

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RHC_RhinoUnWeldMeshVertexes")]
    private static extern bool UnweldTopologyVertices([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint mesh, int count, int[] vertices, bool modifyNormals);

    private static unsafe Fin<Mesh> Edited(Mesh mesh, rhino_mesh_edit_kind kind, rhino_mesh_edit_data data)
        => Native.Geometry<Mesh>(kind, made => {
            rhino_mesh_edit edit = new() { kind = kind, data = data };
            return ModelingNative.rhino_mesh_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(mesh), &edit, (ON_Geometry**)made);
        }, mesh);
}
