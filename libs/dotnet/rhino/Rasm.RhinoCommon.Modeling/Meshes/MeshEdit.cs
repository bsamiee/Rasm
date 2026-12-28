using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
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

[Description("What only a mesh has. Every other change is a GeometryEdit")]
public closed record MeshEdit : GeometryEdit {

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

    [Description("Joins the vertices along edges flatter than the angle, or along the edges named")]
    public sealed record Weld(double Angle = double.Pi) : MeshEdit {
        public Seq<int> Edges { get; init; }
        public bool KeepSurfaceParameters { get; init; }
    }

    [Description("Parts the vertices along edges sharper than the angle, or along the edges or at the vertices named")]
    public sealed record Unweld(double Angle = 0d) : MeshEdit {
        public Seq<ComponentIndex> Parts { get; init; }
        public bool ModifyNormals { get; init; } = true;

        internal Fin<Unit> Applied(Mesh mesh)
            => mesh.Within(Parts).Bind(held => {
                int[] at = [.. held.Map(static part => part.Index)];
                return held.Map(static part => part.ComponentIndexType).Distinct().Strict() switch {
                    [ComponentIndexType.MeshTopologyEdge] => Fault.Unless(mesh.UnweldEdge(at, ModifyNormals), RhinoReason.Declined, this),
                    [ComponentIndexType.MeshTopologyVertex] =>
                        Fault.Unless(UnweldTopologyVertices(owner: null, Interop.NativeGeometryNonConstPointer(mesh), at.Length, at, ModifyNormals), RhinoReason.Declined, this),
                    _ => Fault.Of(RhinoReason.Mismatched, Parts),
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

    // --- [REPAIR]

    public sealed record HealNaked(double Distance) : MeshEdit;

    public sealed record MatchEdges(double Distance) : MeshEdit { public bool Ratchet { get; init; } }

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

    // --- [FACES]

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

    public sealed record SwapEdge(int Edge) : MeshEdit;

    // --- [SHAPE]

    public sealed record Refine(int Level) : MeshEdit {
        public Option<LoopFormula> Loop { get; init; }
        public CreaseEdges NakedEdges { get; init; } = CreaseEdges.Auto;

        internal override Option<IO<EditShapes>> Reported(Conditions conditions, GeometryBase subject)
            => subject is Mesh mesh ? MeshRefinement.Refined(mesh, this, track: true).Map(static made => new EditShapes(made.Mesh) {
                Correspondence = Some((true, made.Vertices.Map(static (to, from) =>
                    (new ComponentIndex(ComponentIndexType.MeshVertex, from), new ComponentIndex(ComponentIndexType.MeshVertex, to))).Strict())),
            }) : None;
    }

    public sealed record Reduce(int Faces) : MeshEdit {
        public bool AllowDistortion { get; init; }
        public int Accuracy { get; init; } = 10;
        public bool NormalizeSize { get; init; }
        public Seq<int> FaceTags { get; init; }
        public Seq<ComponentIndex> Locked { get; init; }

        public IO<(Mesh Mesh, Seq<int> FaceTags, Option<string> Message)> Tagged(Conditions conditions, Mesh subject)
            => Operations.Detached(Seq(subject), held => EditStage.Geometry<Mesh>().Apply(held[0], mesh => Applied(conditions, mesh)))
                .Map(static made => (made.Value, toSeq(made.Result.FaceTags).Strict(), Conversions.Present(made.Result.Error)));

        internal IO<ReduceMeshParameters> Applied(Conditions conditions, Mesh mesh)
            => from valid in IO.lift(Fault.Unless(Faces > 0 && Accuracy is >= 1 and <= 10, RhinoReason.OutOfRange, (Faces, Accuracy)))
               from aligned in IO.lift(() => Fault.Unless(FaceTags.IsEmpty || FaceTags.Count == mesh.Faces.Count, RhinoReason.Mismatched, (FaceTags.Count, mesh.Faces.Count)))
               from held in IO.lift(() => Picked(mesh, Locked))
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

    internal override bool SelfContained => this is not (Displace or ShutLines or Texture or ColorsFrom);

    internal override unsafe Option<Step<Mesh>> OnMesh(Conditions conditions)
        => this switch {
            Weld { Edges.IsEmpty: true } weld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(weld.Angle, weld.KeepSurfaceParameters))),
            Weld weld => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, weld.Edges).Bind(held => {
                fixed (int* first = held.AsSpan())
                    return Edited(this, mesh, rhino_mesh_edit_kind.weld_edges, new() { weld = new() { edges = first, count = (nuint)held.Count } });
            }))),
            Unweld { Parts.IsEmpty: true } unweld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(unweld.Angle, unweld.ModifyNormals))),
            Unweld unweld => Step.Write<Mesh>(mesh => IO.lift(() => unweld.Applied(mesh))),
            CombineIdentical combine => Step.Write<Mesh>(mesh => IO.lift(() => ignore(mesh.Vertices.CombineIdentical(combine.IgnoreNormals, combine.IgnoreAttributes)))),
            Align { Vertices.IsEmpty: true } align => Counted(mesh => mesh.Vertices.Align(align.Distance, align.OnlyNaked, align.Average)),
            Align align => Step.At<Mesh>(ComponentIndexType.MeshVertex, align.Vertices, (mesh, held) => {
                bool[] mask = Mask(mesh.Vertices.Count, held);
                return mesh.Vertices.Align(align.Distance, align.Average,
                    align.OnlyNaked ? mask.Zip(mesh.GetNakedEdgePointStatus(), static (chosen, naked) => chosen && naked) : mask) >= 0;
            }),
            HealNaked heal => Step.Of<Mesh>(mesh => mesh.HealNakedEdges(heal.Distance)),
            MatchEdges match => Step.Of<Mesh>(mesh => mesh.MatchEdges(match.Distance, match.Ratchet)),
            CullShells cull => Step.Then<Mesh>(cull.Applied),
            Patch patch => Step.Write<Mesh>(mesh => IO.lift(() => Picked(mesh, patch.Components, edges: patch.Components.Count is 2)).Bind(held => Calls.Accepted(() => mesh.PatchSingleFace(held)))),
            Plain plain => Counted(plain.Change),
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
            CollapseFaces collapse => Step.Write<Mesh>(mesh => IO.lift(() => collapse.Applied(mesh))),
            SwapEdge swap => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [swap.Edge], static (mesh, held) =>
                mesh.TopologyEdges.IsSwappableEdge(held[0]) && mesh.TopologyEdges.SwapEdge(held[0])),
            Refine refine => Step.Then<Mesh>(mesh => MeshRefinement.Refined(mesh, refine, track: false).Map(static made => made.Mesh)),
            Reduce reduce => Step.Write<Mesh>(mesh => reduce.Applied(conditions, mesh).Map(static _ => unit)),
            Displace { Relief: MeshDisplacementInfo texture } => Modified<Mesh>(mesh => mesh.WithDisplacement(texture)),
            Displace displace => Step.Write<Mesh>(displace.Relief.Raise),
            SoftenEdges soften => Modified<Mesh>(mesh => mesh.WithEdgeSoftening(soften.Radius, soften.Chamfer, soften.Faceted, soften.Force,
                RhinoMath.ToDegrees(soften.Angle.IfNone(conditions.Tolerances.Angle)))),
            ShutLines shut => Modified<Mesh>(mesh => mesh.WithShutLining(shut.Faceted, conditions.Tolerances.Absolute, shut.Curves)),
            Texture texture => Step.Write<Mesh>(mesh => IO.lift(() => mesh.SetTextureCoordinates(texture.Mapping, texture.Xform, texture.Lazy, texture.SeamCheck))),
            ColorsFrom colors => Step.Of<Mesh>(mesh => mesh.CreateVertexColorsFromBitmap(colors.Document, colors.Mapping, colors.Xform, colors.Image)),
            CompleteAttributes complete => Step.Then<Mesh>(mesh => IO.lift(() => Edited(this, mesh, rhino_mesh_edit_kind.fill_attributes, new() {
                fill = new() {
                    attributes = (complete.Normals ? rhino_mesh_attribute_flags.normals : rhino_mesh_attribute_flags.none)
                        | (complete.TextureCoordinates ? rhino_mesh_attribute_flags.texture_coordinates : rhino_mesh_attribute_flags.none)
                        | (complete.Colors.IsSome ? rhino_mesh_attribute_flags.colors : rhino_mesh_attribute_flags.none)
                        | (complete.PrincipalCurvatures ? rhino_mesh_attribute_flags.curvatures : rhino_mesh_attribute_flags.none),
                    cached_texture_coordinates = complete.CachedTextureCoordinates,
                    color = Native.Argb(Conversions.Unset(complete.Colors)),
                },
            }))),
            Partition { Vertices: <= 0 } or Partition { Triangles: <= 0 } => Refused<Mesh>(RhinoReason.OutOfRange),
            Partition partition => Step.Of<Mesh>(mesh => mesh.CreatePartitions(partition.Vertices, partition.Triangles)),
        };

    private static Step<Mesh> Counted(Func<Mesh, long> change) => Step.Count(change, static count => count >= 0);

    internal static Unit Outward(Mesh mesh)
        => Conversions.Present(mesh.SolidOrientation() < 0, mesh)
            .Iter(static inward => inward.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true));

    private static Fin<Seq<ComponentIndex>> Picked(Mesh mesh, Seq<ComponentIndex> corners, bool edges = false)
        => Calls.Each(corners, (corner, index) => Fault.Ensure(corner,
            held => held.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex
                || (edges && held.ComponentIndexType is ComponentIndexType.MeshTopologyEdge), RhinoReason.Mismatched, index)).Bind(held => mesh.Within(held));

    private static long Dropped(Mesh? extracted) {
        using (extracted) return extracted?.Faces.Count ?? 0L;
    }

    internal static bool[] Mask(int count, Seq<int> held) => [.. Enumerable.Range(0, count).Select(toHashSet(held).Contains)];

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RHC_RhinoUnWeldMeshVertexes")]
    private static extern bool UnweldTopologyVertices([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint mesh, int count, int[] vertices, bool modifyNormals);

    internal static Seq<int> VerticesAt(Mesh mesh, ComponentIndex vertex)
        => vertex.ComponentIndexType is ComponentIndexType.MeshVertex ? [vertex.Index] : toSeq(mesh.TopologyVertices.MeshVertexIndices(vertex.Index));

    internal static unsafe Fin<Mesh> Edited(GeometryEdit subject, Mesh mesh, rhino_mesh_edit_kind kind, rhino_mesh_edit_data data)
        => Native.Geometry<Mesh>(subject, made => {
            rhino_mesh_edit edit = new() { kind = kind, data = data };
            return ModelingNative.rhino_mesh_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(mesh), &edit, (ON_Geometry**)made);
        }, mesh);
}
