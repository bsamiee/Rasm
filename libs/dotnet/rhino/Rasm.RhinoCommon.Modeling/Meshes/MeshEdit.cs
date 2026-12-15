using System.Drawing;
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

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class QuadSplit {
    public static readonly QuadSplit Default = new(0);
    public static readonly QuadSplit ShortDiagonal = new(1);
    public static readonly QuadSplit LongDiagonal = new(2);
    public static readonly QuadSplit MinimumArea = new(3);
    public static readonly QuadSplit MaximumArea = new(4);
    public static readonly QuadSplit MinimumNormalAngle = new(5);
    public static readonly QuadSplit MaximumNormalAngle = new(6);
}

public closed record FaceCollapse {
    public sealed record Length(double Edge) : FaceCollapse { public bool Longer { get; init; } }

    public sealed record Area(double Below, double Above) : FaceCollapse;

    public sealed record AspectRatio(double Below) : FaceCollapse;

    public sealed record Face(int Index) : FaceCollapse;
}

public closed record Refinement {
    public sealed record CatmullClark : Refinement;

    public sealed record Loop(LoopFormula Formula) : Refinement;
}

public closed record FacePatch {
    public sealed record VertexEdge(ComponentIndex Vertex, int Edge) : FacePatch;

    public sealed record TwoEdges(int First, int Second) : FacePatch;

    public sealed record ThreeVertices(ComponentIndex A, ComponentIndex B, ComponentIndex C) : FacePatch;

    internal Fin<Seq<ComponentIndex>> On(Mesh mesh)
        => Fin.Succ(this switch {
            VertexEdge patch => (Corners: Seq(patch.Vertex), Edges: Seq(patch.Edge)),
            TwoEdges patch => (Corners: Seq<ComponentIndex>(), Edges: Seq(patch.First, patch.Second)),
            ThreeVertices patch => (Corners: Seq(patch.A, patch.B, patch.C), Edges: Seq<int>()),
        })
            .Bind(sides => Products.Each(sides.Corners, static (corner, at) => corner.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex
                    ? Fin.Succ(corner)
                    : Fault.Of(RhinoReason.Mismatched, corner.ComponentIndexType, at))
                .Bind(corners => mesh.Within(corners + sides.Edges.Map(static edge => new ComponentIndex(ComponentIndexType.MeshTopologyEdge, edge)))));
}

public closed record MeshEdit : GeometryEdit<Mesh> {

    // --- [SEAMS]

    public sealed record Weld(double Angle) : MeshEdit { public bool KeepSurfaceParameters { get; init; } }

    public sealed record WeldEdges(Seq<int> Edges) : MeshEdit;

    public sealed record Unweld(double Angle) : MeshEdit { public bool ModifyNormals { get; init; } = true; }

    public sealed record UnweldEdges(Seq<int> Edges) : MeshEdit { public bool ModifyNormals { get; init; } = true; }

    public sealed record UnweldVertices(Seq<int> Vertices) : MeshEdit { public bool ModifyNormals { get; init; } = true; }

    public sealed record CombineIdentical : MeshEdit {
        public bool IgnoreNormals { get; init; }
        public bool IgnoreAttributes { get; init; }
    }

    public sealed record Align(double Distance) : MeshEdit {
        public bool Average { get; init; }
        public Seq<int> Vertices { get; init; }
    }

    // --- [REPAIR]

    public sealed record Rebuild : MeshEdit {
        public bool PreserveTexture { get; init; } = true;
        public bool PreserveColors { get; init; } = true;
    }

    public sealed record HealNaked(double Distance) : MeshEdit;

    public sealed record MatchEdges(double Distance) : MeshEdit { public bool Ratchet { get; init; } }

    public sealed record FillHoles : MeshEdit { public Option<int> Edge { get; init; } }

    public sealed record Patch(FacePatch Face) : MeshEdit;

    public sealed record UnifyNormals : MeshEdit;

    public sealed record ComputeNormals : MeshEdit;

    public sealed record Flip : MeshEdit {
        public bool VertexNormals { get; init; } = true;
        public bool FaceNormals { get; init; } = true;
        public bool Winding { get; init; } = true;
        public bool NgonBoundaries { get; init; } = true;
    }

    public sealed record CullUnused : MeshEdit;

    public sealed record CullDegenerate : MeshEdit { public bool ZeroArea { get; init; } }

    public sealed record CullDuplicates : MeshEdit;

    // --- [FACES]

    public sealed record DeleteFaces(Seq<int> Faces) : MeshEdit { public bool Compact { get; init; } = true; }

    public sealed record KeepFaces(Seq<int> Faces) : MeshEdit;

    public sealed record MergeFaces(int Edge) : MeshEdit;

    public sealed record MergeCoplanar : MeshEdit {
        public Option<double> Distance { get; init; }
        public Option<double> Angle { get; init; }
    }

    public sealed record Triangulate(QuadSplit Split) : MeshEdit {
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

    public sealed record Collapse(FaceCollapse By) : MeshEdit;

    public sealed record CollapseEdge(int Edge) : MeshEdit;

    public sealed record CollapseVertex(int Vertex) : MeshEdit { public Option<int> Into { get; init; } }

    public sealed record SwapEdge(int Edge) : MeshEdit;

    public sealed record SplitEdge(int Edge, Seq<double> At) : MeshEdit;

    // --- [SHAPE]

    public sealed record Refine(Refinement Scheme, int Level) : MeshEdit { public CreaseEdges NakedEdges { get; init; } = CreaseEdges.Auto; }

    public sealed record Reduce(int Faces) : MeshEdit {
        public bool AllowDistortion { get; init; }
        public int Accuracy { get; init; } = 10;
        public bool NormalizeSize { get; init; }
        public Seq<int> FaceTags { get; init; }
        public Seq<ComponentIndex> Locked { get; init; }
    }

    public sealed record Smooth(Smoothing Smoothing) : MeshEdit {
        public int Iterations { get; init; } = 1;
        public Seq<int> Vertices { get; init; }
    }

    public sealed record Displace(MeshDisplacementInfo Displacement) : MeshEdit;

    public sealed record SoftenEdges(double Radius) : MeshEdit {
        public bool Chamfer { get; init; }
        public bool Faceted { get; init; }
        public bool Force { get; init; }
        public double Angle { get; init; } = double.Pi / 6d;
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

    // --- [STEPS]

    public override unsafe Step<Mesh> Step(Conditions conditions)
        => this switch {
            Weld weld => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(weld.Angle, weld.KeepSurfaceParameters))),
            WeldEdges weld => Edited(weld.Edges.Map(static edge => new ComponentIndex(ComponentIndexType.MeshTopologyEdge, edge)), rasm_rhino_mesh_edit_kind.weld_edges, weld.Edges, [],
                (edges, _) => new() { weld = new() { edges = (int*)edges, count = (nuint)weld.Edges.Count } }),
            Unweld unweld => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(unweld.Angle, unweld.ModifyNormals))),
            UnweldEdges unweld => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, unweld.Edges, (mesh, held) => mesh.UnweldEdge(held, unweld.ModifyNormals)),
            UnweldVertices unweld => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyVertex, unweld.Vertices, (mesh, held) => mesh.UnweldVertices(held, unweld.ModifyNormals)),
            CombineIdentical combine => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() => ignore(mesh.Vertices.CombineIdentical(combine.IgnoreNormals, combine.IgnoreAttributes)))),
            Align align => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshVertex, align.Vertices, (mesh, held) => mesh.Vertices.Align(align.Distance, align.Average, Mask(mesh.Vertices.Count, held)) >= 0),
            Rebuild rebuild => Documents.Editing.Step.Then<Mesh>(mesh => Products.Of(() => Mesh.RebuildMesh(mesh, rebuild.PreserveTexture, rebuild.PreserveColors))),
            HealNaked heal => Documents.Editing.Step.Of<Mesh>(mesh => mesh.HealNakedEdges(heal.Distance)),
            MatchEdges match => Documents.Editing.Step.Of<Mesh>(mesh => mesh.MatchEdges(match.Distance, match.Ratchet)),
            FillHoles { Edge: var edge } => edge.Match(
                Some: hole => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [hole], static (mesh, held) => held.ForAll(mesh.FillHole)),
                None: static () => Documents.Editing.Step.Of<Mesh>(static mesh => mesh.FillHoles())),
            Patch patch => Documents.Editing.Step.Then<Mesh>(mesh => IO.lift(() => patch.Face.On(mesh)).Bind(held => Products.Accepted(() => mesh.PatchSingleFace(held))).Map(_ => mesh)),
            UnifyNormals => Documents.Editing.Step.Count<Mesh>(static mesh => mesh.UnifyNormals(), static count => count >= 0),
            ComputeNormals => Documents.Editing.Step.Of<Mesh>(static mesh => mesh.FaceNormals.ComputeFaceNormals() && mesh.Normals.ComputeNormals()),
            Flip flip => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() => mesh.Flip(flip.VertexNormals, flip.FaceNormals, flip.Winding, flip.NgonBoundaries))),
            CullUnused => Documents.Editing.Step.Count<Mesh>(static mesh => mesh.Vertices.CullUnused(), static count => count >= 0),
            CullDegenerate { ZeroArea: true } => Documents.Editing.Step.Count<Mesh>(static mesh => {
                int repaired = 0;
                return mesh.Faces.RemoveZeroAreaFaces(ref repaired) + repaired;
            }, static count => count >= 0),
            CullDegenerate => Documents.Editing.Step.Count<Mesh>(static mesh => mesh.Faces.CullDegenerateFaces(), static count => count >= 0),
            CullDuplicates => Documents.Editing.Step.Write<Mesh>(static mesh => IO.lift(() => Optional(mesh.Faces.ExtractDuplicateFaces()).Iter(static extracted => extracted.Dispose()))),
            DeleteFaces delete => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshFace, toSeq(delete.Faces.Distinct()), (mesh, held) => mesh.Faces.DeleteFaces(held, delete.Compact) == held.Count),
            KeepFaces keep => Documents.Editing.Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshFace, keep.Faces))
                .Bind(held => Products.Of(() => Mesh.CreateFromFilteredFaceList(mesh, Mask(mesh.Faces.Count, held))))),
            MergeFaces merge => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [merge.Edge], static (mesh, held) => held.ForAll(mesh.Faces.MergeAdjacentFaces)),
            MergeCoplanar merge => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() =>
                ignore(mesh.MergeAllCoplanarFaces(merge.Distance.IfNone(conditions.Tolerances.Absolute), merge.Angle.IfNone(conditions.Tolerances.Angle))))),
            Triangulate split => Documents.Editing.Step.Count<Mesh>(mesh =>
                mesh.Faces.ConvertNonPlanarQuadsToTriangles(Conversions.Unset(split.PlanarTolerance), Conversions.Unset(split.AngleTolerance), split.Split.Key), static count => count >= 0),
            Quadrangulate quads => Documents.Editing.Step.Of<Mesh>(mesh => mesh.Faces.ConvertTrianglesToQuads(quads.Angle, quads.DiagonalRatio)),
            AddNgons ngons => Documents.Editing.Step.Count<Mesh>(mesh =>
                mesh.Ngons.AddPlanarNgons(conditions.Tolerances.Absolute, ngons.MinimumSides, ngons.MinimumFaces, ngons.AllowHoles), static count => count >= 0),
            RemoveNgons { InvalidOnly: false, Ngons.IsEmpty: true } => Documents.Editing.Step.Count<Mesh>(static mesh => mesh.Ngons.RemoveAllNgons(), static count => count >= 0),
            RemoveNgons remove => Documents.Editing.Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshNgon, remove.Ngons.IsEmpty ? toSeq(Enumerable.Range(0, mesh.Ngons.Count)) : remove.Ngons)
                    .Map(held => mesh.Ngons.RemoveNgons(remove.InvalidOnly ? held.Filter(index => mesh.Ngons.IsValid(index) is 0u) : held)))
                .Map(_ => mesh)),
            Subdivide { Faces.IsEmpty: true } => Documents.Editing.Step.Of<Mesh>(static mesh => mesh.Subdivide()),
            Subdivide subdivide => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshFace, subdivide.Faces, static (mesh, held) => mesh.Subdivide(held)),
            Collapse { By: FaceCollapse.Length length } => Documents.Editing.Step.Count<Mesh>(mesh => mesh.CollapseFacesByEdgeLength(length.Longer, length.Edge), static count => count >= 0),
            Collapse { By: FaceCollapse.Area area } => Documents.Editing.Step.Count<Mesh>(mesh => mesh.CollapseFacesByArea(area.Below, area.Above), static count => count >= 0),
            Collapse { By: FaceCollapse.AspectRatio ratio } => Documents.Editing.Step.Count<Mesh>(mesh => mesh.CollapseFacesByByAspectRatio(ratio.Below), static count => count >= 0),
            Collapse { By: FaceCollapse.Face face } => Edited([new(ComponentIndexType.MeshFace, face.Index)], rasm_rhino_mesh_edit_kind.collapse_face, [], [], (_, _) => new() { face = face.Index }),
            CollapseEdge collapse => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [collapse.Edge], static (mesh, held) => held.ForAll(mesh.TopologyEdges.CollapseEdge)),
            CollapseVertex collapse => Edited(
                [new(ComponentIndexType.MeshTopologyVertex, collapse.Vertex), .. collapse.Into.Map(static into => new ComponentIndex(ComponentIndexType.MeshTopologyVertex, into)).ToSeq()],
                rasm_rhino_mesh_edit_kind.collapse_vertex, [], [], (_, _) => new() { vertex = new() { vertex = collapse.Vertex, into = Conversions.Unset(collapse.Into) } }),
            SwapEdge swap => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [swap.Edge], static (mesh, held) =>
                held.ForAll(edge => mesh.TopologyEdges.IsSwappableEdge(edge) && mesh.TopologyEdges.SwapEdge(edge))),
            SplitEdge { At.Count: 0 } split => Documents.Editing.Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.OutOfRange, (split.Edge, split.At.Count)))),
            SplitEdge { At.Count: 1 } split => Documents.Editing.Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [split.Edge], (mesh, held) => held.ForAll(edge => split.At.ForAll(at => mesh.TopologyEdges.SplitEdge(edge, at)))),
            SplitEdge split => Edited([new(ComponentIndexType.MeshTopologyEdge, split.Edge)], rasm_rhino_mesh_edit_kind.split_edge, [], split.At,
                (_, at) => new() { split = new() { parameters = (double*)at, count = (nuint)split.At.Count, edge = split.Edge } }),
            Refine { Scheme: Refinement.Loop loop, NakedEdges: CreaseEdges.NakedFixed, Level: > 0 } refine => Documents.Editing.Step.Then<Mesh>(mesh =>
                (from token in cancelToken
                 from refined in toSeq(Enumerable.Range(0, refine.Level)).FoldM(mesh, (previous, _) =>
                     from held in ReferenceEquals(previous, mesh) ? IO.pure(previous) : use(() => previous)
                     from made in Products.Of(() => Mesh.CreateRefinedLoopMesh(held, loop.Formula, new RefinementSettings { Level = 1, NakedEdgeMode = CreaseEdges.NakedSmooth, ContinueRequest = token }))
                     let naked = held.GetNakedEdgePointStatus()
                     let corners = toSeq(held.Vertices.ToPoint3fArray().Index().DistinctBy(static vertex => vertex.Item).Index().Where(pair => naked[pair.Item.Index])).Strict()
                     from moved in IO.lift(() => corners.Iter(pair => made.Vertices[pair.Index] = pair.Item.Item))
                     from textured in when(made.TextureCoordinates.Count > 0, IO.lift(() => corners.Iter(pair => made.TextureCoordinates[pair.Index] = held.TextureCoordinates[pair.Item.Index]))).As()
                     from rebuilt in IO.lift(made.RebuildNormals)
                     select made).As()
                 select refined).Bracket()),
            Refine refine => Documents.Editing.Step.Then<Mesh>(mesh =>
                from token in cancelToken
                let settings = new RefinementSettings { Level = refine.Level, NakedEdgeMode = refine.NakedEdges, ContinueRequest = token }
                from refined in Products.Of(() => refine.Scheme switch {
                    Refinement.CatmullClark => Mesh.CreateRefinedCatmullClarkMesh(mesh, settings),
                    Refinement.Loop loop => Mesh.CreateRefinedLoopMesh(mesh, loop.Formula, settings),
                })
                select refined),
            Reduce reduce => Documents.Editing.Step.Then<Mesh>(mesh =>
                from token in cancelToken
                let parameters = new ReduceMeshParameters {
                    DesiredPolygonCount = reduce.Faces,
                    AllowDistortion = reduce.AllowDistortion,
                    Accuracy = reduce.Accuracy,
                    NormalizeMeshSize = reduce.NormalizeSize,
                    FaceTags = [.. reduce.FaceTags],
                    LockedComponents = [.. reduce.Locked],
                    CancelToken = token,
                    ProgressReporter = conditions.Progress.ValueUnsafe(),
                }
                from reduced in IO.lift(() => mesh.Reduce(parameters, threaded: false))
                from accepted in IO.lift(() => reduced ? Fin.Succ(unit) : Fault.Of(RhinoReason.Declined, nameof(Mesh.Reduce), inner: Conversions.Present(parameters.Error).Map(static report => Error.New(report))))
                select mesh),
            Smooth smooth => smooth.Smoothing.Meshes(smooth.Iterations, smooth.Vertices),
            Displace displace => Documents.Editing.Step.Then<Mesh>(mesh => Products.Of(() => mesh.WithDisplacement(displace.Displacement))),
            SoftenEdges soften => Documents.Editing.Step.Then<Mesh>(mesh => Products.Of(() => mesh.WithEdgeSoftening(soften.Radius, soften.Chamfer, soften.Faceted, soften.Force, RhinoMath.ToDegrees(soften.Angle)))),
            ShutLines shut => Documents.Editing.Step.Then<Mesh>(mesh => Products.Of(() => mesh.WithShutLining(shut.Faceted, conditions.Tolerances.Absolute, shut.Curves))),
            Texture texture => Documents.Editing.Step.Write<Mesh>(mesh => IO.lift(() => mesh.SetTextureCoordinates(texture.Mapping, texture.Xform, texture.Lazy, texture.SeamCheck))),
            ColorsFrom colors => Documents.Editing.Step.Of<Mesh>(mesh => mesh.CreateVertexColorsFromBitmap(colors.Document, colors.Mapping, colors.Xform, colors.Image)),
            CompleteAttributes complete => Edited([], rasm_rhino_mesh_edit_kind.fill_attributes, [], [], (_, _) => new() {
                fill = new() {
                    attributes = (complete.Normals ? rasm_rhino_mesh_attribute_flags.normals : rasm_rhino_mesh_attribute_flags.none)
                        | (complete.TextureCoordinates ? rasm_rhino_mesh_attribute_flags.texture_coordinates : rasm_rhino_mesh_attribute_flags.none)
                        | (complete.Colors.IsSome ? rasm_rhino_mesh_attribute_flags.colors : rasm_rhino_mesh_attribute_flags.none)
                        | (complete.PrincipalCurvatures ? rasm_rhino_mesh_attribute_flags.curvatures : rasm_rhino_mesh_attribute_flags.none),
                    cached_texture_coordinates = complete.CachedTextureCoordinates,
                    color = Native.Argb(Conversions.Unset(complete.Colors)),
                },
            }),
            Partition partition => Documents.Editing.Step.Of<Mesh>(mesh => mesh.CreatePartitions(partition.Vertices, partition.Triangles)),
        };

    private static bool[] Mask(int count, Seq<int> held) => held.IsEmpty ? [.. Enumerable.Repeat(true, count)] : [.. Enumerable.Range(0, count).Select(held.ToHashSet().Contains)];

    private static unsafe Step<Mesh> Edited(
        Seq<ComponentIndex> components, rasm_rhino_mesh_edit_kind kind, Seq<int> indices, Seq<double> parameters, Func<nint, nint, rasm_rhino_mesh_edit_data> data)
        => Documents.Editing.Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(components).Bind(_ => Native.Geometry<Mesh>(kind, made => {
            fixed (int* held = indices.AsSpan())
            fixed (double* at = parameters.AsSpan()) {
                rasm_rhino_mesh_edit edit = new() { kind = kind, data = data((nint)held, (nint)at) };
                return ModelingNative.rasm_rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
            }
        }, mesh))));
}
