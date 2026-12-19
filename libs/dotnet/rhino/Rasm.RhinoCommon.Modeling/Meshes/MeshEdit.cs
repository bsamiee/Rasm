using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Telemetry;
using Rasm.Traversals;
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

public closed record Refinement {
    public sealed record CatmullClark : Refinement;

    public sealed record Loop(LoopFormula Formula) : Refinement;
}

public closed record FacePatch {
    public sealed record VertexEdge(ComponentIndex Vertex, int Edge) : FacePatch;

    public sealed record TwoEdges(int First, int Second) : FacePatch;

    public sealed record ThreeVertices(ComponentIndex A, ComponentIndex B, ComponentIndex C) : FacePatch;

    internal Fin<Seq<ComponentIndex>> On(Mesh mesh) {
        (Seq<ComponentIndex> corners, Seq<int> edges) = this switch {
            VertexEdge patch => (Seq(patch.Vertex), Seq(patch.Edge)),
            TwoEdges patch => (Seq<ComponentIndex>(), Seq(patch.First, patch.Second)),
            ThreeVertices patch => (Seq(patch.A, patch.B, patch.C), Seq<int>()),
        };
        return Calls.Each(corners, static (corner, at) => corner.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex
                ? Fin.Succ(corner)
                : Fault.Of(RhinoReason.Mismatched, corner.ComponentIndexType, at))
            .Bind(held => mesh.Within(held + edges.Map(static edge => new ComponentIndex(ComponentIndexType.MeshTopologyEdge, edge))));
    }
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
        public bool OnlyNaked { get; init; }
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

    public sealed record UnifyNormals : MeshEdit {
        public static IO<int> Count(Mesh mesh)
            => Calls.OnGeometry([mesh], IO.lift(Fin<int> () => mesh.UnifyNormals(countOnly: true) switch {
                >= 0 and var count => count,
                var count => Fault.Of(RhinoReason.Declined, count),
            }));
    }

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

    public sealed record CollapseByEdgeLength(double Edge) : MeshEdit { public bool Longer { get; init; } }

    public sealed record CollapseByArea(double Below, double Above) : MeshEdit;

    public sealed record CollapseByAspectRatio(double Below) : MeshEdit;

    public sealed record CollapseFace(int Face) : MeshEdit;

    public sealed record CollapseEdge(int Edge) : MeshEdit;

    public sealed record CollapseVertex(int Vertex) : MeshEdit { public Option<int> Into { get; init; } }

    public sealed record SwapEdge(int Edge) : MeshEdit;

    public sealed record SplitEdge(int Edge, Seq<double> At) : MeshEdit;

    public sealed record SplitAtPoint(int Edge, Point3d Point) : MeshEdit;

    // --- [SHAPE]

    public sealed record Refine(Refinement Scheme, int Level) : MeshEdit {
        public CreaseEdges NakedEdges { get; init; } = CreaseEdges.Auto;

        internal IO<Mesh> Refined(Mesh mesh)
            => from valid in IO.lift(Fault.Unless(Level >= 0, RhinoReason.OutOfRange, Level))
               from mode in IO.lift(Conversions.Known(NakedEdges))
               from token in cancelToken
               from made in Scheme switch {
                   Refinement.CatmullClark => Applied(mesh, mode, Mesh.CreateRefinedCatmullClarkMesh, token),
                   Refinement.Loop loop => IO.lift(Conversions.Known(loop.Formula))
                       .Bind(formula => Applied(mesh, mode, (prior, pass) => Mesh.CreateRefinedLoopMesh(prior, formula, pass), token)),
               }
               select made;

        private IO<Mesh> Applied(Mesh mesh, CreaseEdges mode, Func<Mesh, RefinementSettings, Mesh> refine, CancellationToken token) {
            bool loop = Scheme is Refinement.Loop;
            bool precise = mesh.Vertices.UseDoublePrecisionVertices;
            bool restore = mode is CreaseEdges.NakedFixed && Level > 0 && (loop || precise);
            RefinementSettings settings = new() { Level = restore ? 1 : Level, NakedEdgeMode = restore && loop ? CreaseEdges.NakedSmooth : mode, ContinueRequest = token };
            return restore
                ? toSeq(Enumerable.Range(1, Level)).FoldM(mesh, (prior, level) => {
                    IO<Mesh> next = Scopes.Transfer(Calls.Of(() => refine(prior, settings)), made => Restored(prior, made, level, precise));
                    return level == Level ? next : Scopes.Acquired(next);
                }).Bracket()
                : Calls.Of(() => refine(mesh, settings));
        }

        private IO<Mesh> Restored(Mesh prior, Mesh made, int level, bool precise)
            => from naked in IO.lift(prior.GetNakedEdgePointStatus)
               let corners = toHashMap(Scheme is Refinement.Loop
                   ? Enumerable.Range(0, prior.Vertices.Count).DistinctBy(index => prior.Vertices[index]).Index()
                   : Enumerable.Range(0, prior.Vertices.Count).Select(source => (Index: made.Vertices.Count - prior.Vertices.Count + source, Item: source)))
               let textured = prior.TextureCoordinates.Count == prior.Vertices.Count && made.TextureCoordinates.Count == made.Vertices.Count
               from widened in IO.lift(() => made.Vertices.UseDoublePrecisionVertices |= precise)
               from restored in IO.lift(() => Fault.Unless(
                   corners.Filter((_, source) => naked[source]).ForAll((index, source) => made.Vertices.SetVertex(index, prior.Vertices.Point3dAt(source))
                       && (!textured || !SharedUv(prior, source) || made.TextureCoordinates.SetTextureCoordinate(index, prior.TextureCoordinates[source]))),
                   RhinoReason.Declined, level))
               from midpoints in IO.lift(() => Fault.Unless(
                   !precise || made.GetNakedEdgePointStatus().Index().Where(pair => pair.Item && !corners.ContainsKey(pair.Index))
                       .Select(pair => (pair.Index, Ends: made.Vertices.GetConnectedVertices(pair.Index).Where(corners.ContainsKey).Select(end => prior.Vertices.Point3dAt(corners[end])).ToArray()))
                       .ToArray().All(edge => edge.Ends is [var a, var b] && made.Vertices.SetVertex(edge.Index, (a + b) / 2d)), RhinoReason.Declined, level))
               from rebuilt in IO.lift(made.RebuildNormals)
               select made;

        private bool SharedUv(Mesh mesh, int vertex)
            => Scheme is not Refinement.Loop
                || mesh.TopologyVertices.MeshVertexIndices(mesh.TopologyVertices.TopologyVertexIndex(vertex))
                    .All(index => mesh.TextureCoordinates[index] == mesh.TextureCoordinates[vertex]);
    }

    public sealed record Reduce(int Faces) : MeshEdit {
        public bool AllowDistortion { get; init; }
        public int Accuracy { get; init; } = 10;
        public bool NormalizeSize { get; init; }
        public Seq<int> FaceTags { get; init; }
        public Seq<ComponentIndex> Locked { get; init; }

        public IO<(Mesh Mesh, Seq<int> FaceTags, Option<string> Message)> Tagged(Conditions conditions, Mesh subject)
            => EditStage.Geometry<Mesh>().Apply(subject, mesh => Applied(conditions, mesh))
                .Map(static made => (made.Value, toSeq(made.Result.FaceTags).Strict(), Conversions.Present(made.Result.Error)));

        internal IO<ReduceMeshParameters> Applied(Conditions conditions, Mesh mesh)
            => from valid in IO.lift(Fault.Unless(Faces > 0 && Accuracy is >= 1 and <= 10, RhinoReason.OutOfRange, (Faces, Accuracy)))
               from aligned in IO.lift(() => Fault.Unless(FaceTags.IsEmpty || FaceTags.Count == mesh.Faces.Count, RhinoReason.Mismatched, (FaceTags.Count, mesh.Faces.Count)))
               from held in IO.lift(() => mesh.Within(Locked))
               from vertices in IO.lift(Calls.Each(held, static (component, index) => Fault.Unless(
                   component.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex, RhinoReason.Mismatched, component, index)))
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
               from accepted in (token.IsCancellationRequested, reduced) switch {
                   (true, _) => IO.fail<Unit>(Errors.Cancelled),
                   (false, true) => unitIO,
                   (false, false) => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, nameof(Mesh.Reduce),
                       inner: Conversions.Present(parameters.Error).Map(static report => Error.New(report)))),
               }
               select parameters;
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

    public override unsafe Step<Mesh> Stepped(Conditions conditions)
        => this switch {
            Weld weld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(weld.Angle, weld.KeepSurfaceParameters))),
            WeldEdges weld => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, weld.Edges).Bind(edges => {
                fixed (int* first = edges.AsSpan())
                    return Edited(mesh, rhino_mesh_edit_kind.weld_edges, new() { weld = new() { edges = first, count = (nuint)edges.Count } });
            }))),
            Unweld unweld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(unweld.Angle, unweld.ModifyNormals))),
            UnweldEdges unweld => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, unweld.Edges, (mesh, held) => mesh.UnweldEdge(held, unweld.ModifyNormals)),
            UnweldVertices unweld when OperatingSystem.IsWindows() => Step.At<Mesh>(ComponentIndexType.MeshTopologyVertex, unweld.Vertices, (mesh, held) => {
                bool changed = !held.IsEmpty && UnweldOnWindows(owner: null, Interop.NativeGeometryNonConstPointer(mesh), held.Count, [.. held], unweld.ModifyNormals);
                GC.KeepAlive(mesh);
                return changed;
            }),
            UnweldVertices unweld => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyVertex, unweld.Vertices).Bind(vertices => {
                fixed (int* first = vertices.AsSpan())
                    return Edited(mesh, rhino_mesh_edit_kind.unweld_vertices, new() {
                        unweld = new() { vertices = first, count = (nuint)vertices.Count, modifies_normals = unweld.ModifyNormals },
                    });
            }))),
            CombineIdentical combine => Step.Write<Mesh>(mesh => IO.lift(() => ignore(mesh.Vertices.CombineIdentical(combine.IgnoreNormals, combine.IgnoreAttributes)))),
            Align { Vertices.IsEmpty: true } align => Counted(mesh => mesh.Vertices.Align(align.Distance, align.OnlyNaked, align.Average)),
            Align align => Step.At<Mesh>(ComponentIndexType.MeshVertex, align.Vertices, (mesh, held) => {
                bool[] mask = Mask(mesh.Vertices.Count, held);
                return mesh.Vertices.Align(align.Distance, align.Average,
                    align.OnlyNaked ? mask.Zip(mesh.GetNakedEdgePointStatus(), static (chosen, naked) => chosen && naked) : mask) >= 0;
            }),
            Rebuild rebuild => Step.Then<Mesh>(mesh => Calls.Of(() => Mesh.RebuildMesh(mesh, rebuild.PreserveTexture, rebuild.PreserveColors))),
            HealNaked heal => Step.Of<Mesh>(mesh => mesh.HealNakedEdges(heal.Distance)),
            MatchEdges match => Step.Of<Mesh>(mesh => mesh.MatchEdges(match.Distance, match.Ratchet)),
            FillHoles { Edge: var edge } => edge.Match(
                Some: hole => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [hole], static (mesh, held) => held.ForAll(mesh.FillHole)),
                None: static () => Step.Of<Mesh>(static mesh => mesh.FillHoles())),
            Patch patch => Step.Write<Mesh>(mesh => IO.lift(() => patch.Face.On(mesh)).Bind(held => Calls.Accepted(() => mesh.PatchSingleFace(held)))),
            UnifyNormals => Counted(static mesh => mesh.UnifyNormals()),
            ComputeNormals => Step.Of<Mesh>(static mesh => mesh.FaceNormals.ComputeFaceNormals() && mesh.Normals.ComputeNormals()),
            Flip flip => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Flip(flip.VertexNormals, flip.FaceNormals, flip.Winding, flip.NgonBoundaries))),
            CullUnused => Counted(static mesh => mesh.Vertices.CullUnused()),
            CullDegenerate { ZeroArea: true } => Counted(static mesh => {
                int repaired = 0;
                int removed = mesh.Faces.RemoveZeroAreaFaces(ref repaired);
                return removed < 0 ? removed : removed + repaired;
            }),
            CullDegenerate => Counted(static mesh => mesh.Faces.CullDegenerateFaces()),
            CullDuplicates => Step.Write<Mesh>(static mesh => IO.lift(() => Optional(mesh.Faces.ExtractDuplicateFaces()).Iter(static extracted => extracted.Dispose()))),
            DeleteFaces delete => Step.At<Mesh>(ComponentIndexType.MeshFace, delete.Faces, (mesh, held) => {
                int[] faces = [.. held.Distinct()];
                return mesh.Faces.DeleteFaces(faces, delete.Compact) == faces.Length;
            }),
            KeepFaces keep => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshFace, keep.Faces))
                .Bind(held => Calls.Of(() => Mesh.CreateFromFilteredFaceList(mesh, Mask(mesh.Faces.Count, held))))),
            MergeFaces merge => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [merge.Edge], static (mesh, held) => held.ForAll(mesh.Faces.MergeAdjacentFaces)),
            MergeCoplanar merge => Step.Write<Mesh>(mesh => IO.lift(() =>
                ignore(mesh.MergeAllCoplanarFaces(merge.Distance.IfNone(conditions.Tolerances.Absolute), merge.Angle.IfNone(conditions.Tolerances.Angle))))),
            Triangulate split => Counted(mesh =>
                mesh.Faces.ConvertNonPlanarQuadsToTriangles(Conversions.Unset(split.PlanarTolerance), Conversions.Unset(split.AngleTolerance), split.Split.Key)),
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
            CollapseByEdgeLength length => Counted(mesh => mesh.CollapseFacesByEdgeLength(length.Longer, length.Edge)),
            CollapseByArea area => Counted(mesh => mesh.CollapseFacesByArea(area.Below, area.Above)),
            CollapseByAspectRatio ratio => Counted(mesh => mesh.CollapseFacesByByAspectRatio(ratio.Below)),
            CollapseFace face => Step.Then<Mesh>(mesh => IO.lift(() =>
                mesh.Within(ComponentIndexType.MeshFace, [face.Face]).Bind(_ => Edited(mesh, rhino_mesh_edit_kind.collapse_face, new() { face = face.Face })))),
            CollapseEdge collapse => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [collapse.Edge], static (mesh, held) => held.ForAll(mesh.TopologyEdges.CollapseEdge)),
            CollapseVertex collapse => Step.Then<Mesh>(mesh => IO.lift(() =>
                mesh.Within(ComponentIndexType.MeshTopologyVertex, Seq(collapse.Vertex) + collapse.Into.ToSeq())
                    .Bind(_ => Edited(mesh, rhino_mesh_edit_kind.collapse_vertex, new() {
                        vertex = new() { vertex = collapse.Vertex, into = Conversions.Unset(collapse.Into) },
                    })))),
            SwapEdge swap => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [swap.Edge], static (mesh, held) =>
                held.ForAll(edge => mesh.TopologyEdges.IsSwappableEdge(edge) && mesh.TopologyEdges.SwapEdge(edge))),
            SplitAtPoint { Point.IsValid: false } split => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.Invalid, split.Point))),
            SplitAtPoint split => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [split.Edge], (mesh, held) =>
                mesh.TopologyEdges.SplitEdge(held[0], split.Point)),
            SplitEdge split => Step.Then<Mesh>(mesh =>
                from valid in IO.lift(Fault.Unless(!split.At.IsEmpty, RhinoReason.OutOfRange, (split.Edge, split.At.Count)))
                from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, [split.Edge]))
                from positions in IO.lift(Calls.Each(split.At, static (at, index) =>
                    Fault.Unless(at is >= 0d and <= 1d, RhinoReason.OutOfRange, at, index).Map(_ => at)))
                from made in positions.Count is 1
                    ? Calls.Accepted(() => mesh.TopologyEdges.SplitEdge(held[0], positions[0])).Map(_ => mesh)
                    : IO.lift(() => {
                        fixed (double* at = positions.AsSpan())
                            return Edited(mesh, rhino_mesh_edit_kind.split_edge, new() {
                                split = new() { parameters = at, count = (nuint)positions.Count, edge = held[0] },
                            });
                    })
                select made),
            Refine refine => Step.Then<Mesh>(refine.Refined),
            Reduce reduce => Step.Write<Mesh>(mesh => reduce.Applied(conditions, mesh).Map(static _ => unit)),
            Smooth smooth => smooth.Smoothing.Meshes(smooth.Iterations, smooth.Vertices),
            Displace displace => Modified(mesh => mesh.WithDisplacement(displace.Displacement)),
            SoftenEdges soften => Modified(mesh => mesh.WithEdgeSoftening(soften.Radius, soften.Chamfer, soften.Faceted, soften.Force, RhinoMath.ToDegrees(soften.Angle))),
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

    private Step<Mesh> Modified(Func<Mesh, Mesh?> modify)
        => Step.Then<Mesh>(mesh => Calls.Of(() => modify(mesh))
            | @catch(static error => error.IsExceptional && !error.IsCancellation, error => IO.fail<Mesh>(Fault.Of(RhinoReason.Declined, this, inner: error))));

    private static Step<Mesh> Counted(Func<Mesh, long> change) => Step.Count(change, static count => count >= 0);

    private static bool[] Mask(int count, Seq<int> held) => [.. Enumerable.Range(0, count).Select(toHashSet(held).Contains)];

    // --- [NATIVE]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RHC_RhinoUnWeldMeshVertexes")]
    private static extern bool UnweldOnWindows([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint mesh, int count, int[] vertices, bool modifyNormals);

    private static unsafe Fin<Mesh> Edited(Mesh mesh, rhino_mesh_edit_kind kind, rhino_mesh_edit_data data)
        => Native.Geometry<Mesh>(kind, made => {
            rhino_mesh_edit edit = new() { kind = kind, data = data };
            return ModelingNative.rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh);
}
