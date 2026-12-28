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

[SmartEnum]
public sealed partial class MeshCleanup {
    public static readonly MeshCleanup CullUnusedVertices = new(static mesh => mesh.Vertices.CullUnused());
    public static readonly MeshCleanup CullDegenerateFaces = new(static mesh => mesh.Faces.CullDegenerateFaces());
    public static readonly MeshCleanup CullZeroAreaFaces = new(static mesh => {
        int repaired = 0;
        int removed = mesh.Faces.RemoveZeroAreaFaces(ref repaired);
        return removed < 0 ? removed : removed + repaired;
    });
    public static readonly MeshCleanup CullDuplicateFaces = new(static mesh => {
        using Mesh? extracted = mesh.Faces.ExtractDuplicateFaces();
        return extracted?.Faces.Count ?? 0;
    });
    public static readonly MeshCleanup UnifyNormals = new(static mesh => mesh.UnifyNormals());
    public static readonly MeshCleanup ComputeNormals = new(static mesh => mesh.FaceNormals.ComputeFaceNormals() && mesh.Normals.ComputeNormals() ? mesh.Normals.Count : -1);

    [UseDelegateFromConstructor]
    internal partial int Apply(Mesh mesh);

    public static implicit operator MeshEdit(MeshCleanup cleanup) => new MeshEdit.Clean(cleanup);
}

[SmartEnum]
public sealed partial class MeshEdgeChange {
    public static readonly MeshEdgeChange Collapse = new(static (mesh, edge) => mesh.TopologyEdges.CollapseEdge(edge));
    public static readonly MeshEdgeChange Swap = new(static (mesh, edge) => mesh.TopologyEdges.IsSwappableEdge(edge) && mesh.TopologyEdges.SwapEdge(edge));
    public static readonly MeshEdgeChange MergeFaces = new(static (mesh, edge) => mesh.Faces.MergeAdjacentFaces(edge));

    [UseDelegateFromConstructor]
    internal partial bool Apply(Mesh mesh, int edge);
}

public readonly union MeshSeam(double, Seq<ComponentIndex>);

public readonly union EdgeSplit(Seq<double>, Point3d);

public readonly union FacePatch((ComponentIndex Vertex, int Edge), (int First, int Second), (ComponentIndex A, ComponentIndex B, ComponentIndex C)) {
    internal Fin<Seq<ComponentIndex>> On(Mesh mesh)
        => this switch {
            ValueTuple<ComponentIndex, int>(var vertex, var edge) => Vertices([vertex]).Bind(corners => mesh.Within(corners.Add(new ComponentIndex(ComponentIndexType.MeshTopologyEdge, edge)))),
            ValueTuple<int, int>(var a, var b) => mesh.Within([new ComponentIndex(ComponentIndexType.MeshTopologyEdge, a), new ComponentIndex(ComponentIndexType.MeshTopologyEdge, b)]),
            ValueTuple<ComponentIndex, ComponentIndex, ComponentIndex>(var a, var b, var c) => Vertices([a, b, c]).Bind(mesh.Within),
            null => Fault.Of(RhinoReason.Missing, nameof(FacePatch)),
        };

    internal static Fin<Seq<ComponentIndex>> Vertices(Seq<ComponentIndex> corners)
        => Calls.Each(corners, static (corner, index) => Fault.Ensure(corner,
            static held => held.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex, RhinoReason.Mismatched, index));
}

public closed record MeshEdit : GeometryEdit<Mesh> {

    // --- [SEAMS]

    public sealed record Weld(MeshSeam At) : MeshEdit { public bool KeepSurfaceParameters { get; init; } }

    public sealed record Unweld(MeshSeam At) : MeshEdit { public bool ModifyNormals { get; init; } = true; }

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
            => from vertices in IO.lift(() => FacePatch.Vertices(Changes.Map(static row => row.At)).Bind(mesh.Within))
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
                from joined in kept.Count == shells.Count
                    ? IO.pure(mesh)
                    : Scopes.Transfer(static () => new Mesh(), whole => IO.lift(() => whole.Append(kept)).Map(_ => whole))
                select joined).Bracket();
    }

    public sealed record Patch(FacePatch Face) : MeshEdit;

    public sealed record Clean(MeshCleanup Cleanup) : MeshEdit;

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

    public sealed record CollapseByEdgeLength(double Edge) : MeshEdit { public bool Longer { get; init; } }

    public sealed record CollapseByArea(double Below, double Above) : MeshEdit;

    public sealed record CollapseByAspectRatio(double Below) : MeshEdit;

    public sealed record CollapseFace(int Face) : MeshEdit;

    public sealed record CollapseVertex(int Vertex) : MeshEdit { public Option<int> Into { get; init; } }

    public sealed record ChangeEdge(int Edge, MeshEdgeChange Change) : MeshEdit;

    public sealed record SplitEdge(int Edge, EdgeSplit At) : MeshEdit;

    // --- [SHAPE]

    public sealed record Refine(Refinement Scheme, int Level) : MeshEdit {
        public CreaseEdges NakedEdges { get; init; } = CreaseEdges.Auto;

        public IO<(Mesh Mesh, Seq<int> Vertices)> Tracked(Mesh mesh) => Calls.OnGeometry([mesh], Scheme.Refined(mesh, Level, NakedEdges, track: true));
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
               from held in IO.lift(() => FacePatch.Vertices(Locked).Bind(vertices => mesh.Within(vertices)))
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

    public sealed record Smooth(Smoothing Smoothing) : MeshEdit {
        public int Iterations { get; init; } = 1;
        public Seq<int> Vertices { get; init; }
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
            Weld weld => weld.At switch {
                double angle => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(angle, weld.KeepSurfaceParameters))),
                Seq<ComponentIndex> edges => Step.Then<Mesh>(mesh => IO.lift(() => Picked(mesh, ComponentIndexType.MeshTopologyEdge, edges).Bind(held => {
                    fixed (int* first = held.AsSpan())
                        return Edited(mesh, rhino_mesh_edit_kind.weld_edges, new() { weld = new() { edges = first, count = (nuint)held.Count } });
                }))),
                null => Absent(nameof(MeshSeam)),
            },
            Unweld unweld => unweld.At switch {
                double angle => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(angle, unweld.ModifyNormals))),
                Seq<ComponentIndex> vertices when vertices.Head.Exists(static first => first.ComponentIndexType is ComponentIndexType.MeshTopologyVertex) =>
                    At(ComponentIndexType.MeshTopologyVertex, vertices, (mesh, held) => {
                        bool changed = UnweldTopologyVertices(owner: null, Interop.NativeGeometryNonConstPointer(mesh), held.Count, [.. held], unweld.ModifyNormals);
                        GC.KeepAlive(mesh);
                        return changed;
                    }),
                Seq<ComponentIndex> edges => At(ComponentIndexType.MeshTopologyEdge, edges, (mesh, held) => mesh.UnweldEdge(held, unweld.ModifyNormals)),
                null => Absent(nameof(MeshSeam)),
            },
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
            FillHoles { Edges.IsEmpty: true, Longest.IsNone: true } => Step.Of<Mesh>(static mesh => mesh.FillHoles()),
            FillHoles fill => Step.Write<Mesh>(mesh => fill.Applied(conditions, mesh)),
            CullShells cull => Step.Then<Mesh>(cull.Applied),
            Patch patch => Step.Write<Mesh>(mesh => IO.lift(() => patch.Face.On(mesh)).Bind(held => Calls.Accepted(() => mesh.PatchSingleFace(held)))),
            Clean clean => Counted(mesh => clean.Cleanup.Apply(mesh)),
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
            CollapseVertex collapse => Step.Then<Mesh>(mesh => IO.lift(() =>
                mesh.Within(ComponentIndexType.MeshTopologyVertex, Seq(collapse.Vertex) + collapse.Into.ToSeq())
                    .Bind(_ => Edited(mesh, rhino_mesh_edit_kind.collapse_vertex, new() {
                        vertex = new() { vertex = collapse.Vertex, into = Conversions.Unset(collapse.Into) },
                    })))),
            ChangeEdge change => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [change.Edge], (mesh, held) => change.Change.Apply(mesh, held[0])),
            SplitEdge split => split.At switch {
                Point3d { IsValid: false } point => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.Invalid, point))),
                Point3d point => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, [split.Edge], (mesh, held) => mesh.TopologyEdges.SplitEdge(held[0], point)),
                Seq<double> parameters => Step.Then<Mesh>(mesh =>
                    from valid in IO.lift(Fault.Unless(!parameters.IsEmpty, RhinoReason.OutOfRange, (split.Edge, parameters.Count)))
                    from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, [split.Edge]))
                    from positions in IO.lift(Calls.Each(parameters, static (at, index) =>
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
                null => Absent(nameof(EdgeSplit)),
            },
            Refine refine => Step.Then<Mesh>(mesh => refine.Scheme.Refined(mesh, refine.Level, refine.NakedEdges, track: false).Map(static made => made.Mesh)),
            Reduce reduce => Step.Write<Mesh>(mesh => reduce.Applied(conditions, mesh).Map(static _ => unit)),
            Smooth smooth => smooth.Smoothing.Meshes(smooth.Iterations, smooth.Vertices),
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

    private static Step<Mesh> Absent(string choice) => Step.Then<Mesh>(_ => IO.fail<Mesh>(Fault.Of(RhinoReason.Missing, choice)));

    private static Step<Mesh> At(ComponentIndexType kind, Seq<ComponentIndex> picks, Func<Mesh, Seq<int>, bool> change)
        => Step.Write<Mesh>(mesh => IO.lift(() => Picked(mesh, kind, picks).Bind(held => Fault.Unless(change(mesh, held), RhinoReason.Declined, picks))));

    private static Fin<Seq<int>> Picked(Mesh mesh, ComponentIndexType kind, Seq<ComponentIndex> picks)
        => Fault.Unless(!picks.IsEmpty, RhinoReason.Missing, kind)
            .Bind(_ => Calls.Each(picks, (pick, index) => Fault.Ensure(pick, held => held.ComponentIndexType == kind, RhinoReason.Mismatched, index).Map(static held => held.Index)))
            .Bind(indices => mesh.Within(kind, indices));

    private static Step<Mesh> Counted(Func<Mesh, long> change) => Step.Count(change, static count => count >= 0);

    private static bool[] Mask(int count, Seq<int> held) => [.. Enumerable.Range(0, count).Select(toHashSet(held).Contains)];

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RHC_RhinoUnWeldMeshVertexes")]
    private static extern bool UnweldTopologyVertices([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint mesh, int count, int[] vertices, bool modifyNormals);

    private static unsafe Fin<Mesh> Edited(Mesh mesh, rhino_mesh_edit_kind kind, rhino_mesh_edit_data data)
        => Native.Geometry<Mesh>(kind, made => {
            rhino_mesh_edit edit = new() { kind = kind, data = data };
            return ModelingNative.rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh);
}
