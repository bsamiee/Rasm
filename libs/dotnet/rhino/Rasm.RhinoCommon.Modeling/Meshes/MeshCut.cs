using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshCutting {
    public HostSetting SplitAtCoplanar { get; init; }

    public HostSetting CreateNgons { get; init; }

    public bool CompleteOpenCuts { get; init; }

    internal static Seq<Finding> Diagnostics(Seq<Point3d> openCutEnds, Option<string> log = default)
        => log.Map(static Finding (text) => new Finding.Log(text)).ToSeq() + Finding.Locations((DefectKind.BadIntersections, openCutEnds));

    internal IO<T> Options<T>(Conditions conditions, Func<T> fresh) where T : MeshSplitOptions
        => from log in use(static () => new TextLog())
           from token in cancelToken
           let options = fresh()
           from chosen in IO.lift(() => (
                   SplitAtCoplanar.Apply(unit, enabled => ignore(options.SplitAtCoplanar = enabled)),
                   CreateNgons.Apply(unit, enabled => ignore(options.CreateNgons = enabled)))
               .Apply(static (_, _) => unit).As())
           from configured in IO.lift(() => {
               options.Tolerance = conditions.Tolerances.MeshIntersection;
               options.CancellationToken = token;
               options.TextLog = log;
               options.CompleteOpenCuts = CompleteOpenCuts;
               options.RequestOpenCutEnds = true;
               conditions.Progress.Iter(reporter => options.ProgressReporter = reporter);
           })
           select options;
}

public sealed record MeshPieces(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Option<Mesh> Remaining { get; init; }

    public Seq<Point3d> OpenCutEnds { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Remaining.ToSeq()];
}

public sealed record WalledMeshes(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Seq<int> Walls { get; init; }

    public Seq<ComponentIndex> Moved { get; init; }
}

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

    public sealed record ExtractNonManifoldEdges : MeshCut { public bool HangingOnly { get; init; } }

    public sealed record ExtractDuplicateFaces : MeshCut;

    public sealed record ExtractFaces(Seq<int> Indices) : MeshCut;

    // --- [CUTS]

    public IO<MeshPieces> Run(Conditions conditions, Mesh mesh) {
        IO<MeshPieces> Split(MeshCutting cutting, Func<MeshSplitOptions, Mesh[]?> cut)
            => cutting.Options(conditions, static () => new MeshSplitOptions()).Bind(options =>
                (from answer in Scopes.Captured(() => cut(options) ?? [], static rows => rows)
                 from complete in options.CancellationToken.Active
                 from pieces in Calls.Many(() => answer, minimum: 0)
                 let ends = Conversions.Rows(options.OpenCutEnds)
                 select new MeshPieces(pieces) { OpenCutEnds = ends, Findings = MeshCutting.Diagnostics(ends, Conversions.Present(options.TextLog.ToString())) }).BracketFail()).Bracket();

        static IO<MeshPieces> Pieces(Func<Mesh[]?> cut) => Calls.Many(() => cut() ?? [], minimum: 0).Map(static pieces => new MeshPieces(pieces));

        static IO<MeshPieces> Divided(Func<Mesh[]> cut)
            => Pieces(cut).Bind(pieces => pieces.Values.Count is 1
                ? IO.lift(pieces.Dispose).Map(static _ => new MeshPieces())
                : IO.pure(pieces));

        IO<MeshPieces> Extract(Func<Mesh, IO<Option<Mesh>>> take) => Scopes.Transfer(Calls.Copied(mesh), copy => take(copy).Map(taken => new MeshPieces(taken.ToSeq()) { Remaining = copy }));

        return Calls.OnGeometry([mesh], this switch {
            ByMeshes cut => Calls.OnGeometry(cut.Cutters.Map(static GeometryBase (cutter) => cutter), Split(cut.Cutting, options => mesh.Split(cut.Cutters, options))),
            BySelf cut => Split(cut.Cutting, mesh.SelfSplit),
            ByPlane { Plane.IsValid: false } cut => IO.fail<MeshPieces>(Fault.Of(RhinoReason.Invalid, cut.Plane)),
            ByPlane cut => Pieces(() => mesh.Split(cut.Plane)),
            ByPolylines cut => Calls.OnGeometry(cut.Curves.Map(static GeometryBase (curve) => curve), Split(new(), options =>
                mesh.SplitWithProjectedPolylines(cut.Curves, conditions.Tolerances.Absolute, options.TextLog, options.CancellationToken, options.ProgressReporter))),
            AtNonManifolds => Split(new(), options => mesh.SplitNon2Manifolds(options.TextLog, options.CancellationToken, options.ProgressReporter)),
            AtUnweldedEdges => Divided(mesh.ExplodeAtUnweldedEdges),
            Disjoint => Divided(mesh.SplitDisjointPieces),
            Partitioned { Vertices: <= 0 } or Partitioned { Faces: <= 0 } => IO.fail<MeshPieces>(Fault.Of(RhinoReason.OutOfRange, this)),
            Partitioned part => Pieces(() => Mesh.PartitionMesh(mesh, part.Vertices, part.Faces)),
            Batched { Maximum: <= 0 } batch => IO.fail<MeshPieces>(Fault.Of(RhinoReason.OutOfRange, batch.Maximum)),
            Batched batch => Pieces(() => Mesh.SplitMesh(mesh, batch.Maximum, batch.Sum, batch.Triangles)),
            ExtractNonManifoldEdges edges => Extract(copy => Calls.Maybe(() => copy.ExtractNonManifoldEdges(edges.HangingOnly))),
            ExtractDuplicateFaces => Extract(static copy => Calls.Maybe(copy.Faces.ExtractDuplicateFaces)),
            ExtractFaces faces => Extract(copy => IO.lift(() => copy.Within(ComponentIndexType.MeshFace, faces.Indices))
                .Bind(held => Calls.Maybe(() => copy.Faces.ExtractFaces(held.Distinct())))),
        });
    }
}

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
        => Calls.OnGeometry([mesh], this switch {
            Offset offset => Calls.Of(() => (mesh.Offset(offset.Distance, offset.Solid, Conversions.Unset(offset.Direction), out List<int> walls), walls))
                .Map(static made => new WalledMeshes(made.Value) { Walls = toSeq(made.Out) }),
            Extruded extruded =>
                (from held in IO.lift(() => mesh.Within(extruded.Components))
                 from modes in IO.lift((
                     extruded.TextureCoordinates.Traverse(static mode => Conversions.Known(mode)).As(),
                     extruded.SurfaceParameters.Traverse(static mode => Conversions.Known(mode)).As(),
                     extruded.FaceDirection.Traverse(static mode => Conversions.Known(mode)).As())
                     .Apply(static (textures, parameters, direction) => (Textures: textures, Parameters: parameters, Direction: direction)).As())
                 from extruder in use(() => new MeshExtruder(mesh, held) {
                     Transform = extruded.By,
                     UVN = extruded.AlongNormals,
                     EdgeBasedUVN = extruded.EdgeFrames,
                     KeepOriginalFaces = extruded.KeepOriginalFaces,
                 })
                 from configured in IO.lift(() => {
                     modes.Textures.Iter(mode => extruder.TextureCoordinateMode = mode);
                     modes.Parameters.Iter(mode => extruder.SurfaceParameterMode = mode);
                     modes.Direction.Iter(mode => extruder.FaceDirectionMode = mode);
                 })
                 from walled in (from result in Scopes.Captured(() => (Accepted: extruder.ExtrudedMesh(out Mesh moved, out List<ComponentIndex> map), Mesh: moved, Map: map),
                                     static answer => [answer.Mesh])
                                 from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, extruded.Components))
                                 from moved in Calls.Of(() => result.Mesh)
                                 select new WalledMeshes(moved) { Moved = Conversions.Rows(result.Map), Walls = Conversions.Rows(extruder.GetWallFaces()) }).BracketFail()
                 select walled).Bracket(),
        });
}
