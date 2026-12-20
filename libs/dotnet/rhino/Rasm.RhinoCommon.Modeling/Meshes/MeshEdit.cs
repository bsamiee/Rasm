using System.Collections.Generic;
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

public readonly union Refinement(Refinement.CatmullClark, LoopFormula) {
    public sealed record CatmullClark;
}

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

        public IO<(Mesh Mesh, Seq<int> Vertices)> Tracked(Mesh mesh) => Calls.OnGeometry([mesh], Refined(mesh, track: true));

        private IO<(Mesh Mesh, Seq<int> Vertices)> Refined(Mesh mesh, bool track)
            => from valid in IO.lift(Fault.Unless(Level >= 0, RhinoReason.OutOfRange, Level))
               from mode in IO.lift(Conversions.Known(NakedEdges))
               from made in Scheme switch {
                   Refinement.CatmullClark => Applied(mesh, mode, track, Mesh.CreateRefinedCatmullClarkMesh),
                   LoopFormula loop => IO.lift(Conversions.Known(loop))
                       .Bind(formula => Applied(mesh, mode, track, (prior, pass) => Mesh.CreateRefinedLoopMesh(prior, formula, pass))),
                   null => IO.fail<(Mesh Mesh, Seq<int> Vertices)>(Fault.Of(RhinoReason.Missing, nameof(Scheme))),
               }
               select made;

        internal IO<Mesh> Refined(Mesh mesh) => Refined(mesh, track: false).Map(static result => result.Mesh);

        private IO<(Mesh Mesh, Seq<int> Vertices)> Applied(Mesh mesh, CreaseEdges mode, bool track, Func<Mesh, RefinementSettings, Mesh> refine) {
            bool loop = Scheme is LoopFormula;
            bool precise = mesh.Vertices.UseDoublePrecisionVertices;
            bool restore = loop || (precise && mode is CreaseEdges.NakedFixed);
            (Mesh Mesh, Seq<int> Vertices) seed = (mesh, track ? toSeq(Enumerable.Range(0, mesh.Vertices.Count)) : []);
            return Level switch {
                0 => Calls.Copied(mesh).Map(copy => (copy, seed.Vertices)),
                1 => Pass(seed, 1),
                _ => Shapes.Successive(seed, toSeq(Enumerable.Range(1, Level)), Pass, static prior => [prior.Mesh]),
            };

            IO<(Mesh Mesh, Seq<int> Vertices)> Pass((Mesh Mesh, Seq<int> Vertices) prior, int level)
                => (from token in cancelToken
                    from ready in token.Active
                    from folded in IO.lift(() => loop ? Welded(prior.Mesh) : (Map: Seq<int>(), Sources: Seq<int>()))
                    from reply in Scopes.Captured(RefinementInput(prior.Mesh, folded)
                        .Map(input => refine(input, new RefinementSettings {
                            Level = 1, NakedEdgeMode = loop ? CreaseEdges.NakedSmooth : mode, ContinueRequest = token,
                        })).Bracket(), static made => [made])
                    from active in token.Active
                    from made in IO.lift(Conversions.Required(reply, level, Scheme))
                    let vertices = loop ? folded.Map : track || restore ? toSeq(Enumerable.Range(made.Vertices.Count - prior.Mesh.Vertices.Count, prior.Mesh.Vertices.Count)) : []
                    from repaired in when(restore, Restored(prior.Mesh, made, vertices, level, precise, mode)).As()
                    from result in IO.lift(() => Calls.Validated<Mesh>(made, Scheme, level))
                    select (result, prior.Vertices.Map(index => vertices[index]).Strict())).BracketFail();
        }

        private static Fin<(Seq<int> Map, Seq<int> Sources)> Welded(Mesh mesh) {
            Point3f[] points = mesh.Vertices.ToPoint3fArray();
            (int Index, IGrouping<Point3f, int> Item)[] groups = [.. points.Index().GroupBy(static row => row.Item, static row => row.Index).Index()];
            bool precise = mesh.Vertices.UseDoublePrecisionVertices;
            return from known in Calls.Each(toSeq(groups), (vertices, _) => Fault.Unless(!precise
                       || vertices.Item.Select(mesh.Vertices.Point3dAt).Distinct().Take(2).Count() is 1,
                       RhinoReason.Mismatched, toSeq(vertices.Item), vertices.Item.First()))
                   let ids = groups.ToFrozenDictionary(static vertices => vertices.Item.Key, static vertices => vertices.Index)
                   select (toSeq(points.Select(point => ids[point])).Strict(), toSeq(groups.Select(static vertices => vertices.Item.First())).Strict());
        }

        private static IO<Mesh> RefinementInput(Mesh source, (Seq<int> Map, Seq<int> Sources) welded)
            => welded.Map.Count == welded.Sources.Count ? IO.pure(source) :
                from compact in use(static () => new Mesh())
                from prepared in IO.lift(() => {
                    Seq<int> indices = welded.Map;
                    compact.Vertices.UseDoublePrecisionVertices = source.Vertices.UseDoublePrecisionVertices;
                    compact.Vertices.AddVertices(welded.Sources.Map(source.Vertices.Point3dAt));
                    compact.Faces.AddFaces(source.Faces.Select(face => face.IsTriangle
                        ? new MeshFace(indices[face.A], indices[face.B], indices[face.C])
                        : new MeshFace(indices[face.A], indices[face.B], indices[face.C], indices[face.D])));
                    Seq<int> textured = source.TextureCoordinates.Count == source.Vertices.Count ? welded.Sources : [];
                    textured.Iter(index => compact.TextureCoordinates.Add(source.TextureCoordinates[index]));
                })
                select compact;

        private static IO<Unit> Restored(Mesh prior, Mesh made, Seq<int> vertices, int level, bool precise, CreaseEdges mode)
            => from token in cancelToken
               let corners = vertices.Index().GroupBy(static pair => pair.Item).ToFrozenDictionary(static corner => corner.Key, static corner => corner.Select(static pair => pair.Index).ToArray())
               let textured = prior.TextureCoordinates.Count == prior.Vertices.Count && made.TextureCoordinates.Count == made.Vertices.Count
               let adjacent = MeshFieldTopology.Incidence(prior)
               from widened in IO.lift(() => made.Vertices.UseDoublePrecisionVertices |= precise)
               from restored in IO.lift(() => toSeq(corners).FoldM(unit, (_, corner) => token.IsCancellationRequested ? Errors.Cancelled :
                   Corner(prior, made, corner.Key, corner.Value, adjacent, mode, textured, level)).As())
               from midpoints in when(precise || mode is CreaseEdges.Auto,
                   IO.lift(() => CreaseMidpoints(prior, made, corners, adjacent, precise, mode, level, token))).As()
               from rebuilt in IO.lift(made.RebuildNormals)
               select unit;

        private static Fin<Unit> Corner(Mesh prior, Mesh made, int target, int[] sources, int[][] adjacent, CreaseEdges mode, bool textured, int level) {
            int source = sources[0];
            int vertex = prior.TopologyVertices.TopologyVertexIndex(source);
            int[] edges = prior.TopologyVertices.ConnectedEdges(vertex) ?? [];
            int[] boundary = [.. edges.Where(edge => adjacent[edge].Length is not 2)];
            bool split = mode is CreaseEdges.Auto && sources.Length > 1;
            bool fixedPoint = mode switch {
                CreaseEdges.NakedFixed => boundary.Length > 0,
                CreaseEdges.CornerFixedOtherCreased => boundary.Length > 0 && edges.Length > 2,
                CreaseEdges.Auto => edges.Length is 0 || sources.Length > 2 || (boundary.Length > 0 && (split || boundary.Length is not 2))
                    || boundary.Any(edge => adjacent[edge].Length > 2) || MeshFieldTopology.Fans(adjacent, edges) > 1,
                CreaseEdges.NakedSmooth => false,
            };
            int[] crease = split && boundary.Length is 0 ? [.. edges.Where(prior.TopologyEdges.IsEdgeUnwelded)] : boundary;
            return !fixedPoint && crease.Length is 0 ? unit :
                from moved in Fault.Unless(made.Vertices.SetVertex(target, Position(prior.Vertices.Point3dAt)), RhinoReason.Declined, level, target)
                from mapped in Fault.Unless(!textured || Texture(), RhinoReason.Declined, level, target)
                select unit;

            Point3d Position(Func<int, Point3d> read) {
                Point3d origin = read(source);
                return fixedPoint ? origin : origin + toSeq(crease).Fold(Vector3d.Zero, (sum, edge) => {
                    IndexPair ends = prior.TopologyEdges.GetTopologyVertices(edge);
                    return sum + (read(prior.TopologyVertices.MeshVertexIndices(ends.I == vertex ? ends.J : ends.I)[0]) - origin);
                }) / (4d * crease.Length);
            }

            bool Texture() {
                Point3d uv = Position(index => new Point3d(prior.TextureCoordinates[index].X, prior.TextureCoordinates[index].Y, 0d));
                return made.TextureCoordinates.SetTextureCoordinate(target, uv.X, uv.Y);
            }
        }

        private static Fin<Unit> CreaseMidpoints(Mesh prior, Mesh made, FrozenDictionary<int, int[]> corners, int[][] adjacent,
            bool precise, CreaseEdges mode, int level, CancellationToken token) {
            IEnumerable<(int Mid, int Source)> childEdges =
                from face in made.Faces
                let count = face.IsTriangle ? 3 : 4
                from at in Enumerable.Range(0, count)
                let corner = corners.GetValueOrDefault(face[at])
                where corner is not null
                from step in new[] { 1, count - 1 }
                select (face[(at + step) % count], corner[0]);
            ILookup<int, int> ends = childEdges.ToLookup(static row => row.Mid, static row => row.Source);
            IEnumerable<(int Target, int[] Sources)> boundary = ends.Select(edge => (Target: edge.Key, Sources: edge.Distinct().ToArray()))
                .Where(row => row.Sources is [var a, var b] && prior.TopologyEdges.GetEdgeIndex(
                    prior.TopologyVertices.TopologyVertexIndex(a), prior.TopologyVertices.TopologyVertexIndex(b)) is >= 0 and var edge
                    && ((precise && adjacent[edge].Length is not 2) || (mode is CreaseEdges.Auto && prior.TopologyEdges.IsEdgeUnwelded(edge))));
            return Calls.Each(toSeq(boundary), (row, _) => token.IsCancellationRequested ? Errors.Cancelled : Midpoint(row.Target, row.Sources)).Map(static _ => unit);

            Fin<Unit> Midpoint(int target, int[] sources) {
                Point3d a = prior.Vertices.Point3dAt(sources[0]);
                Point3d b = prior.Vertices.Point3dAt(sources[1]);
                return Fault.Unless(made.Vertices.SetVertex(target, a + (b - a) * 0.5d), RhinoReason.Declined, level, target);
            }
        }
    }

    public sealed record Reduce(int Faces) : MeshEdit {
        public bool AllowDistortion { get; init; }
        public int Accuracy { get; init; } = 10;
        public bool NormalizeSize { get; init; }
        public Seq<int> FaceTags { get; init; }
        public Seq<ComponentIndex> Locked { get; init; }

        public IO<(Mesh Mesh, Seq<int> FaceTags, Option<string> Message)> Tagged(Conditions conditions, Mesh subject)
            => Recipe<Mesh>.Stage.Apply(subject, mesh => Applied(conditions, mesh))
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

    public sealed record Displace(MeshDisplacementInfo Displacement) : MeshEdit;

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

    // --- [STEPS]

    public override unsafe Step<Mesh> Stepped(Conditions conditions)
        => this switch {
            MoveVertices move => Step.Write<Mesh>(move.Applied),
            Weld weld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Weld(weld.Angle, weld.KeepSurfaceParameters))),
            WeldEdges weld => Step.Then<Mesh>(mesh => IO.lift(() => mesh.Within(ComponentIndexType.MeshTopologyEdge, weld.Edges).Bind(edges => {
                fixed (int* first = edges.AsSpan())
                    return Edited(mesh, rhino_mesh_edit_kind.weld_edges, new() { weld = new() { edges = first, count = (nuint)edges.Count } });
            }))),
            Unweld unweld => Step.Write<Mesh>(mesh => IO.lift(() => mesh.Unweld(unweld.Angle, unweld.ModifyNormals))),
            UnweldEdges unweld => Step.At<Mesh>(ComponentIndexType.MeshTopologyEdge, unweld.Edges, (mesh, held) => mesh.UnweldEdge(held, unweld.ModifyNormals)),
            UnweldVertices unweld => Step.At<Mesh>(ComponentIndexType.MeshTopologyVertex, unweld.Vertices, (mesh, held) => {
                bool changed = !held.IsEmpty && UnweldTopologyVertices(owner: null, Interop.NativeGeometryNonConstPointer(mesh), held.Count, [.. held], unweld.ModifyNormals);
                GC.KeepAlive(mesh);
                return changed;
            }),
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

    private static bool[] Mask(int count, Seq<int> held) => [.. Enumerable.Range(0, count).Select(toHashSet(held).Contains)];

    // --- [NATIVE]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RHC_RhinoUnWeldMeshVertexes")]
    private static extern bool UnweldTopologyVertices([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint mesh, int count, int[] vertices, bool modifyNormals);

    private static unsafe Fin<Mesh> Edited(Mesh mesh, rhino_mesh_edit_kind kind, rhino_mesh_edit_data data)
        => Native.Geometry<Mesh>(kind, made => {
            rhino_mesh_edit edit = new() { kind = kind, data = data };
            return ModelingNative.rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh);
}
