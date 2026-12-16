using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshCutting {
    public Option<bool> SplitAtCoplanar { get; init; }

    public Option<bool> Ngons { get; init; }

    public bool CompleteOpenCuts { get; init; }

    internal IO<T> Options<T>(Conditions conditions, Func<T> fresh) where T : MeshSplitOptions
        => from log in use(static () => new TextLog())
           from token in cancelToken
           from made in IO.lift(fresh)
           from shared in IO.lift(() =>
               (made.Tolerance, made.CancellationToken, made.TextLog, made.CompleteOpenCuts, made.RequestOpenCutEnds) = (conditions.Tolerances.MeshIntersection, token, log, CompleteOpenCuts, true))
           from progress in IO.lift(() => conditions.Progress.Iter(reporter => made.ProgressReporter = reporter))
           from coplanar in IO.lift(() => SplitAtCoplanar.Iter(split => made.SplitAtCoplanar = split))
           from ngons in IO.lift(() => Ngons.Iter(create => made.CreateNgons = create))
           select made;
}

public sealed record MeshPieces(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Option<Mesh> Remaining { get; init; }

    public Seq<Point3d> OpenCutEnds { get; init; }

    public override Seq<GeometryBase> Geometry => base.Geometry + Remaining.Map(static GeometryBase (mesh) => mesh).ToSeq();
}

public sealed record WalledMeshes(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Seq<int> Walls { get; init; }

    public Seq<ComponentIndex> Moved { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshExtraction {
    public sealed record NonManifoldEdges(bool Selective) : MeshExtraction;

    public sealed record DuplicateFaces : MeshExtraction;

    public sealed record Faces(Seq<int> Indices) : MeshExtraction;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshCut : IOperation<Mesh, MeshPieces> {
    public sealed record ByMeshes(Seq<Mesh> Cutters) : MeshCut { public MeshCutting Cutting { get; init; } = new(); }

    public sealed record BySelf : MeshCut { public MeshCutting Cutting { get; init; } = new(); }

    public sealed record ByPlane(Plane Plane) : MeshCut;

    public sealed record ByPolylines(Seq<PolylineCurve> Curves) : MeshCut;

    public sealed record AtNonManifolds : MeshCut;

    public sealed record AtUnweldedEdges : MeshCut;

    public sealed record Disjoint : MeshCut;

    public sealed record Partitioned(int Vertices, int Faces) : MeshCut;

    public sealed record Batched(int Maximum) : MeshCut {
        public bool Sum { get; init; }
        public bool Triangles { get; init; }
    }

    public sealed record Extracted(MeshExtraction Faces) : MeshCut;

    // --- [CUTS]

    public IO<MeshPieces> Run(Conditions conditions, Mesh mesh)
        => this switch {
            ByMeshes cut => Pieces(conditions, cut.Cutting, options => mesh.Split(cut.Cutters, options)),
            BySelf cut => Pieces(conditions, cut.Cutting, options => mesh.SelfSplit(options)),
            ByPlane cut => Pieces(conditions, new(), _ => mesh.Split(cut.Plane)),
            ByPolylines cut => Pieces(conditions, new(), options =>
                mesh.SplitWithProjectedPolylines(cut.Curves, conditions.Tolerances.Absolute, options.TextLog, options.CancellationToken, options.ProgressReporter)),
            AtNonManifolds => Pieces(conditions, new(), options => mesh.SplitNon2Manifolds(options.TextLog, options.CancellationToken, options.ProgressReporter)),
            AtUnweldedEdges => Pieces(conditions, new(), _ => Divided(mesh.ExplodeAtUnweldedEdges())),
            Disjoint => Pieces(conditions, new(), _ => Divided(mesh.SplitDisjointPieces())),
            Partitioned partitioned => Pieces(conditions, new(), _ => Mesh.PartitionMesh(mesh, partitioned.Vertices, partitioned.Faces)),
            Batched batched => Pieces(conditions, new(), _ => Mesh.SplitMesh(mesh, batched.Maximum, batched.Sum, batched.Triangles)),
            Extracted extracted =>
                (from copy in Products.Copied(mesh)
                 from taken in extracted.Faces switch {
                     MeshExtraction.NonManifoldEdges edges => Products.Maybe(() => copy.ExtractNonManifoldEdges(edges.Selective)),
                     MeshExtraction.DuplicateFaces => Products.Maybe(copy.Faces.ExtractDuplicateFaces),
                     MeshExtraction.Faces faces => IO.lift(() => copy.Within(ComponentIndexType.MeshFace, faces.Indices)).Bind(held => Products.Maybe(() => copy.Faces.ExtractFaces(held))),
                 }
                 select new MeshPieces(taken.ToSeq()) { Remaining = copy }).BracketFail(),
        };

    private static IO<MeshPieces> Pieces(Conditions conditions, MeshCutting cutting, Func<MeshSplitOptions, Mesh[]?> cut)
        => (from options in cutting.Options(conditions, static () => new MeshSplitOptions())
            from pieces in Products.Many(() => cut(options) ?? [], required: false)
            select new MeshPieces(pieces) {
                OpenCutEnds = Conversions.Rows(options.OpenCutEnds),
                Findings = Conversions.Present(options.TextLog.ToString()).Map(static Finding (text) => new Finding.Log(text)).ToSeq(),
            }).Bracket();

    private static Mesh[] Divided(Mesh[] pieces) => pieces is [var only] ? fun(only.Dispose)().Return<Mesh[]>([]) : pieces;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshThickening : IOperation<Mesh, WalledMeshes> {
    public sealed record Offset(double Distance) : MeshThickening {
        public bool Solid { get; init; }
        public Option<Vector3d> Direction { get; init; }
    }

    public sealed record Extruded(Seq<ComponentIndex> Components, Transform By) : MeshThickening {
        public bool AlongNormals { get; init; }
        public bool EdgeFrames { get; init; }
        public bool KeepOriginalFaces { get; init; }
        public Option<MeshExtruderParameterMode> TextureCoordinates { get; init; }
        public Option<MeshExtruderParameterMode> SurfaceParameters { get; init; }
        public Option<MeshExtruderFaceDirectionMode> FaceDirection { get; init; }
    }

    // --- [THICKENING]

    public IO<WalledMeshes> Run(Conditions conditions, Mesh mesh)
        => this switch {
            Offset offset => Products.Of(() => (mesh.Offset(offset.Distance, offset.Solid, Conversions.Unset(offset.Direction), out List<int> walls), walls))
                .Map(static made => new WalledMeshes(made.Value) { Walls = toSeq(made.Out) }),
            Extruded extruded =>
                (from held in IO.lift(() => mesh.Within(extruded.Components))
                 from extruder in use(() => new MeshExtruder(mesh, held) {
                     Transform = extruded.By,
                     UVN = extruded.AlongNormals,
                     EdgeBasedUVN = extruded.EdgeFrames,
                     KeepOriginalFaces = extruded.KeepOriginalFaces,
                 })
                 from textures in IO.lift(() => extruded.TextureCoordinates.Iter(mode => extruder.TextureCoordinateMode = mode))
                 from parameters in IO.lift(() => extruded.SurfaceParameters.Iter(mode => extruder.SurfaceParameterMode = mode))
                 from direction in IO.lift(() => extruded.FaceDirection.Iter(mode => extruder.FaceDirectionMode = mode))
                 from made in Products.Accepted(() => (extruder.ExtrudedMesh(out Mesh moved, out List<ComponentIndex> map), (Mesh: moved, Map: map)))
                 from walled in Products.Of(() => made.Mesh)
                 select new WalledMeshes(walled) { Moved = toSeq(made.Map), Walls = toSeq(extruder.GetWallFaces()) }).Bracket(),
        };
}
