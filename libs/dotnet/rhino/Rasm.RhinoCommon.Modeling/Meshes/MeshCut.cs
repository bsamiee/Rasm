using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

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

public closed record MeshCut : IOperation<Mesh, MeshPieces> {
    public sealed record ByMeshes(Seq<Mesh> Cutters) : MeshCut { public MeshCutting Cutting { get; init; } = new(); }

    public sealed record BySelf : MeshCut { public MeshCutting Cutting { get; init; } = new(); }

    public sealed record ByPlane(Plane Plane) : MeshCut;

    public sealed record ByPolylines(Seq<PolylineCurve> Curves) : MeshCut;
    public static MeshCut NonManifoldEdges { get; } = new Plain(nameof(NonManifoldEdges), static (mesh, options) =>
        mesh.SplitNon2Manifolds(options.TextLog, options.CancellationToken, options.ProgressReporter));
    public static MeshCut UnweldedEdges { get; } = new Plain(nameof(UnweldedEdges), static (mesh, _) => mesh.ExplodeAtUnweldedEdges());
    public static MeshCut DisjointShells { get; } = new Plain(nameof(DisjointShells), static (mesh, _) => mesh.SplitDisjointPieces());

    private sealed record Plain(string Name, Func<Mesh, MeshSplitOptions, Mesh[]?> Parts) : MeshCut {
        public override string ToString() => Name;
    }

    public sealed record Partitioned(int Vertices, int Faces) : MeshCut;

    public sealed record Batched(int Maximum) : MeshCut {
        public bool Sum { get; init; }
        public bool Triangles { get; init; }
    }

    public sealed record ExtractNonManifoldEdges : MeshCut { public bool HangingOnly { get; init; } }

    public static MeshCut ExtractDuplicateFaces { get; } = new Duplicates();

    private sealed record Duplicates : MeshCut { public override string ToString() => nameof(ExtractDuplicateFaces); }

    public sealed record ExtractFaces(Seq<int> Indices) : MeshCut;

    private Seq<GeometryBase> Guides
        => this switch {
            ByMeshes cut => cut.Cutters.Map(static GeometryBase (cutter) => cutter).Strict(),
            ByPolylines cut => cut.Curves.Map(static GeometryBase (curve) => curve).Strict(),
            BySelf or ByPlane or Plain or Partitioned or Batched or ExtractNonManifoldEdges or Duplicates or ExtractFaces => [],
        };

    public IO<MeshPieces> Run(Conditions conditions, Mesh mesh)
        => cancelToken.Bind(token => Operations.Abandonable(Seq<GeometryBase>(mesh) + Guides, held =>
            IO.lift(Conversions.Cast<Mesh>(held[0])).Bind(source => Cut(conditions.Until(token), source, held.Tail))));

    private IO<MeshPieces> Cut(Conditions conditions, Mesh mesh, Seq<GeometryBase> cutters) {
        IO<MeshPieces> Split(MeshCutting cutting, Func<MeshSplitOptions, Mesh[]?> cut)
            => cutting.Options(conditions, static () => new MeshSplitOptions()).Bind(options =>
                (from answer in Scopes.Captured(() => cut(options) ?? [], static rows => rows)
                 from complete in options.CancellationToken.Active
                 from pieces in Calls.Many(() => answer, minimum: 0)
                 let ends = Conversions.Rows(options.OpenCutEnds)
                 select new MeshPieces(pieces) { OpenCutEnds = ends, Findings = MeshCutting.Diagnostics(ends, Conversions.Present(options.TextLog.ToString())) }).BracketFail()).Bracket();

        static IO<MeshPieces> Pieces(Func<Mesh[]?> cut, [CallerArgumentExpression(nameof(cut))] string expression = "")
            => Calls.Many(() => cut() ?? [], minimum: 0, expression).Map(static pieces => new MeshPieces(pieces));

        static IO<MeshPieces> Divided(MeshPieces pieces) => pieces.Values.Count is 1 ? IO.lift(pieces.Dispose).Map(static _ => new MeshPieces()) : IO.pure(pieces);

        IO<MeshPieces> Extract(Func<Mesh, IO<Option<Mesh>>> take) => Scopes.Transfer(Calls.Copied(mesh), copy => take(copy).Map(taken => new MeshPieces(taken.ToSeq()) { Remaining = copy }));

        return this switch {
            ByMeshes cut => Split(cut.Cutting, options => mesh.Split(cutters.OfType<Mesh>(), options)),
            BySelf cut => Split(cut.Cutting, mesh.SelfSplit),
            ByPlane { Plane.IsValid: false } cut => IO.fail<MeshPieces>(Fault.Of(RhinoReason.Invalid, cut.Plane)),
            ByPlane cut => Pieces(() => mesh.Split(cut.Plane)),
            ByPolylines => Split(new(), options => mesh.SplitWithProjectedPolylines(
                cutters.OfType<PolylineCurve>(), conditions.Tolerances.Absolute, options.TextLog, options.CancellationToken, options.ProgressReporter)),
            Plain plain => Split(new(), options => plain.Parts(mesh, options)).Bind(Divided),
            Partitioned { Vertices: <= 0 } or Partitioned { Faces: <= 0 } => IO.fail<MeshPieces>(Fault.Of(RhinoReason.OutOfRange, this)),
            Partitioned part => Pieces(() => Mesh.PartitionMesh(mesh, part.Vertices, part.Faces)),
            Batched { Maximum: <= 0 } batch => IO.fail<MeshPieces>(Fault.Of(RhinoReason.OutOfRange, batch.Maximum)),
            Batched batch => Pieces(() => Mesh.SplitMesh(mesh, batch.Maximum, batch.Sum, batch.Triangles)),
            ExtractNonManifoldEdges edges => Extract(copy => Calls.Maybe(() => copy.ExtractNonManifoldEdges(edges.HangingOnly))),
            Duplicates => Extract(static copy => Calls.Maybe(copy.Faces.ExtractDuplicateFaces)),
            ExtractFaces faces => Extract(copy => IO.lift(() => copy.Within(ComponentIndexType.MeshFace, faces.Indices))
                .Bind(held => Calls.Maybe(() => copy.Faces.ExtractFaces(held.Distinct())))),
        };
    }
}

public closed record MeshCombination : IOperation<Seq<Mesh>, Shapes<Mesh>> {
    public sealed record Joined : MeshCombination { public Option<Seq<Color>> MissingColors { get; init; } }

    public sealed record MatchedEdges(double Distance) : MeshCombination {
        public bool SimpleSplits { get; init; }
        public bool Ratchet { get; init; }
        public bool Average { get; init; }
        public bool Join { get; init; }
    }

    public static MeshCombination Cleaned { get; } = new Plain(nameof(Cleaned));

    private sealed record Plain(string Name) : MeshCombination { public override string ToString() => Name; }

    public sealed record Unwrapped(MeshUnwrapMethod Method) : MeshCombination { public Option<Plane> Symmetry { get; init; } }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes) => Operations.Abandonable(meshes, held => Combined(conditions, held));

    private unsafe IO<Shapes<Mesh>> Combined(Conditions conditions, Seq<Mesh> meshes) {
        Seq<int> indices = toSeq(Range(0, meshes.Count));
        Seq<IO<Mesh>> copies = meshes.Map(static mesh => Calls.Copied(mesh));

        return this switch {
            Joined { MissingColors: var missing } => IO.lift(() => missing.IsSome || Native.Available).Bind(native => native
                ? IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                    nint[] inputs = [.. meshes.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
                    rhino_color[] colors = [.. missing.IfNone([]).Map(Native.Argb)];
                    fixed (nint* first = inputs)
                    fixed (rhino_color* defaults = colors)
                        return ModelingNative.rhino_meshes_join((ON_Geometry**)first, (nuint)inputs.Length, defaults, (nuint)colors.Length, (ON_Geometry**)made);
                }, meshes))
                : Scopes.Transfer(static () => new Mesh(), joined => IO.lift(() => joined.Append(meshes)).Bind(_ => Calls.Of(() => joined))))
                .Map(joined => new Shapes<Mesh>(joined) { Sources = [indices] }),
            MatchedEdges match when !double.IsFinite(match.Distance) || match.Distance < 0d =>
                IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, match.Distance)),
            MatchedEdges match => Scopes.Acquired(Scopes.Transfer(copies))
                .Bind(held => Calls.Many(() => Mesh.MatchEdges(held, match.Distance, match.SimpleSplits, match.Ratchet, match.Average, match.Join)))
                .Bracket()
                .Map(matched => (match.Join, matched.Count) switch {
                    (true, 1) => new Shapes<Mesh>(matched) { Sources = [indices] },
                    (false, var count) when count == meshes.Count => Shapes<Mesh>.Corresponding(matched),
                    _ => new Shapes<Mesh>(matched),
                }),
            Plain =>
                (from results in Scopes.Captured(() => Mesh.CreateFromIterativeCleanup(meshes, conditions.Tolerances.Absolute) ?? new Mesh?[meshes.Count], static rows => rows)
                 from aligned in IO.lift(Fault.Unless(results.Length == meshes.Count, RhinoReason.Mismatched, (results.Length, meshes.Count)))
                 from made in Calls.Each(copies.Map((copy, index) => results[index] is { } cleaned ? Calls.Of(() => cleaned) : Scopes.Acquired(copy)))
                 select Shapes<Mesh>.Corresponding(made)).BracketFail(),
            Unwrapped unwrap =>
                (from method in IO.lift(Conversions.Known(unwrap.Method))
                 from valid in IO.lift(Fault.Unless(unwrap.Symmetry.ForAll(static plane => plane.IsValid), RhinoReason.Invalid, unwrap.Symmetry))
                 from held in Scopes.Acquired(Scopes.Transfer(copies))
                 from unwrapped in (from unwrapper in use(() => new MeshUnwrapper(held))
                                    from symmetric in IO.lift(() => unwrap.Symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
                                    from accepted in Calls.Accepted(() => unwrapper.Unwrap(method))
                                    select unit).Bracket()
                 select Shapes<Mesh>.Corresponding(held)).BracketFail(),
        };
    }
}
