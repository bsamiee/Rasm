using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Commands;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshBooleanShapes(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Result Outcome { get; init; } = Result.Success;

    public Seq<int> Open { get; init; }

    public Seq<(int First, int Second)> Unmerged { get; init; }

    public Seq<(int First, int Second)> Failed { get; init; }

    public Seq<Point3d> OpenCutEnds { get; init; }
}

public sealed record MeshBoolean(SetOperation Operation) : IOperation<Operands<Mesh>, MeshBooleanShapes> {
    public MeshCutting Cutting { get; init; } = new();

    public bool ResolveSelfIntersections { get; init; }

    public Option<double> OverlapTolerance { get; init; }

    public IO<MeshBooleanShapes> Run(Conditions conditions, Operands<Mesh> meshes)
        => Scopes.Transfer(Reported(conditions, meshes), result =>
            IO.lift(result.Outcome.ToFin(Operation).MapFail(error => WithFindings(error, result.Findings)).Map(_ => result)));

    public IO<MeshBooleanShapes> Reported(Conditions conditions, Operands<Mesh> meshes) => meshes.Detached(held => Combined(conditions, held));

    private IO<MeshBooleanShapes> Combined(Conditions conditions, Operands<Mesh> meshes)
        => unitIO.Bind(_ => (
            Cutting.SplitAtCoplanar is HostSetting.Kept && Cutting.CreateNgons is HostSetting.Kept, OverlapTolerance.IsNone) switch {
                _ when Operation == SetOperation.Difference && meshes.Others.IsEmpty =>
                    Scopes.Transfer(meshes.First.Map(static mesh => Calls.Copied(mesh)))
                        .Map(static copies => new MeshBooleanShapes(copies) { Sources = copies.Map(static (_, index) => Seq(index)).Strict() }),
                (true, true) when Native.Available && Operation == SetOperation.Union && meshes.All.Count is 1 =>
                    Completed(conditions, meshes, rhino_mesh_boolean_kind.self_union, new rhino_mesh_boolean()),
                (true, _) when Native.Available => Completed(conditions, meshes, Operation.Map(
                    union: rhino_mesh_boolean_kind.union,
                    intersection: rhino_mesh_boolean_kind.intersection,
                    difference: rhino_mesh_boolean_kind.difference,
                    split: rhino_mesh_boolean_kind.split), new() {
                        completes_open_cuts = Cutting.CompleteOpenCuts,
                        resolves_self_intersections = ResolveSelfIntersections,
                        overlap_tolerance = OverlapTolerance.IfNone(conditions.Tolerances.MeshIntersection),
                    }),
                (true, true) when !Cutting.CompleteOpenCuts => Managed(conditions, meshes),
                (_, true) when Operation == SetOperation.Split && !ResolveSelfIntersections => Split(conditions, meshes),
                _ => IO.fail<MeshBooleanShapes>(Fault.Of(RhinoReason.Unsupported, this)),
            });

    private IO<MeshBooleanShapes> Managed(Conditions conditions, Operands<Mesh> meshes)
        => Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections }).Bind(options =>
            (from answer in Scopes.Captured(Operation.Map<Func<(Mesh[] Meshes, Result Result, int[][] Map)>>(
                 union: () => (Mesh.CreateBooleanUnion(meshes.All, options, out Result result, out int[][] map), result, map),
                 intersection: () => (Mesh.CreateBooleanIntersection(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map),
                 difference: () => (Mesh.CreateBooleanDifference(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map),
                 split: () => (Mesh.CreateBooleanSplit(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map)), static made => made.Meshes ?? [])
             from complete in options.CancellationToken.Active
             let openCutEnds = Conversions.Rows(options.OpenCutEnds)
             let diagnostics = MeshCutting.Diagnostics(openCutEnds, Conversions.Present(options.TextLog.ToString()))
             from ended in IO.lift(answer.Result is Result.Failure or Result.Nothing ? unit : answer.Result.ToFin(Operation))
             from pieces in answer.Result is Result.Success
                 ? Calls.Many(() => answer.Meshes, minimum: 0)
                 : IO.lift(() => Calls.Disposed(toSeq(answer.Meshes ?? [])).Return(Seq<Mesh>()))
             from sources in IO.lift(pieces.IsEmpty ? Seq<Seq<int>>() : Shapes.Owners(answer.Map, pieces.Count))
             let shapes = new MeshBooleanShapes(pieces) {
                 Outcome = answer.Result,
                 Sources = sources,
                 Open = Conversions.Rows(options.OpenResults),
                 Unmerged = Conversions.Rows(options.UnmergedResultPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 Failed = Conversions.Rows(options.FailedInputPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 OpenCutEnds = openCutEnds,
             }
             select shapes with { Findings = diagnostics + (answer.Result is Result.Success ? shapes.Unused(meshes.All.Count) : []) }).BracketFail()).Bracket();

    private IO<MeshBooleanShapes> Split(Conditions conditions, Operands<Mesh> meshes) {
        MeshCut.ByMeshes cut = new(meshes.Others) { Cutting = Cutting };
        return Scopes.Transfer(meshes.First.Map((mesh, index) => cut.Run(conditions.Part(index, meshes.First.Count), mesh)))
            .Map(static rows => Shapes<Mesh>.Sourced(rows.Map(static row => row.Values), made => new MeshBooleanShapes(made) {
                OpenCutEnds = rows.Bind(static row => row.OpenCutEnds).Strict(),
                Findings = rows.Bind(static row => row.Findings).Strict(),
            }));
    }

    private static IO<MeshBooleanShapes> Completed(Conditions conditions, Operands<Mesh> meshes, rhino_mesh_boolean_kind kind, rhino_mesh_boolean settings)
        => (from token in cancelToken
            from answer in Scopes.Captured(
                () => Answered(conditions.Progress, meshes, settings with { kind = kind, tolerance = conditions.Tolerances.MeshIntersection }, token),
                static made => made.Map(static held => held.Pieces).IfFail([]).AsEnumerable().Select(static row => row.Piece))
            from complete in token.Active
            from report in IO.lift(answer)
            from outcome in IO.lift(Conversions.Known(report.Outcome))
            let pieces = report.Pieces
            let facts = report.Facts.ToLookup(static fact => fact.kind)
            let built = new MeshBooleanShapes(pieces.Map(static row => row.Piece).Strict()) {
                Outcome = outcome switch {
                    rhino_mesh_boolean_outcome.declined => Result.Failure,
                    rhino_mesh_boolean_outcome.unchanged => Result.Nothing,
                    rhino_mesh_boolean_outcome.changed => Result.Success,
                },
                Sources = pieces.Map(static row => row.Sources).Strict(),
                Open = pieces.Map(static (row, index) => Conversions.Present(row.Open, index)).Somes().Strict(),
                OpenCutEnds = toSeq(facts[rhino_mesh_boolean_fact_kind.open_cut_end]).Map(static fact => fact.point).Strict(),
                Unmerged = toSeq(facts[rhino_mesh_boolean_fact_kind.unmerged_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                Failed = toSeq(facts[rhino_mesh_boolean_fact_kind.failed_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
            }
            let diagnostics = MeshCutting.Diagnostics(built.OpenCutEnds, report.Log.Head.Bind(static text => Conversions.Present(text)))
            select built with { Findings = diagnostics + (built.Outcome is Result.Success ? built.Unused(meshes.All.Count) : []) }).BracketFail();

    private static unsafe Fin<(rhino_mesh_boolean_outcome Outcome, Seq<(Mesh Piece, Seq<int> Sources, bool Open)> Pieces, Seq<rhino_mesh_boolean_fact> Facts, Seq<string> Log)> Answered(
        Option<IProgress<double>> observer, Operands<Mesh> meshes, rhino_mesh_boolean settings, CancellationToken token) {
        nint[] firsts = [.. meshes.First.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
        nint[] seconds = [.. meshes.Others.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
        using RowReceiver<Seq<(Mesh Piece, Seq<int> Sources, bool Open)>> pieces = RowReceiver.Geometry<rhino_mesh_boolean_result, (Mesh Piece, Seq<int> Sources, bool Open)>(settings.kind,
            static (row, made) => Calls.Validated<Mesh>(made.ValueUnsafe(), nameof(MeshBoolean))
                .Map(piece => (piece, LanguageExt.Seq.createRange(new ReadOnlySpan<int>(row.sources, checked((int)row.source_count))), row.open)));
        using RowReceiver<Seq<rhino_mesh_boolean_fact>> facts = RowReceiver.Of<rhino_mesh_boolean_fact, rhino_mesh_boolean_fact>(settings.kind, static fact => fact);
        using RowReceiver<Seq<string>> log = RowReceiver.Of<rhino_text, string>(settings.kind, Native.Text);
        Fin<rhino_mesh_boolean_outcome> called = pieces.Explained(Observed(observer, progress => Native.Cancelable(cancellation => {
            fixed (nint* first = firsts)
            fixed (nint* second = seconds) {
                rhino_mesh_boolean request = settings with {
                    first = (ON_Geometry**)first,
                    first_count = (nuint)firsts.Length,
                    second = (ON_Geometry**)second,
                    second_count = (nuint)seconds.Length,
                    cancellation = cancellation,
                    progress = progress,
                };
                rhino_mesh_boolean* stated = &request;
                return Native.Value<rhino_mesh_boolean_outcome>(settings.kind,
                    outcome => ModelingNative.rhino_mesh_boolean_create(stated, outcome, pieces.Rows, facts.Rows, log.Rows), meshes.First, meshes.Others);
            }
        }, token)));
        return from noted in facts.Take(called)
               from written in log.Take(called)
               from outcome in called
               from made in pieces.Take(called)
               select (outcome, made, noted, written);
    }

    private static unsafe Fin<T> Observed<T>(Option<IProgress<double>> progress, Func<rhino_progress, Fin<T>> run)
        => progress.Match(
            Some: target => {
                Lock gate = new();
                Fin<double> last = double.NegativeInfinity;
                void Report(double next) {
                    lock (gate) last = last.Bind(previous => next <= previous ? previous : Try.lift(() => {
                        target.Report(next);
                        return next;
                    }).Run());
                }

                using GCHandle<Action<double>> context = new(Report);
                Fin<T> answer = run(new() { context = (void*)GCHandle<Action<double>>.ToIntPtr(context), report = &Progress });
                return last.Bind(_ => answer);
            },
            None: () => run(default));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Progress(void* context, double value) => GCHandle<Action<double>>.FromIntPtr((nint)context).Target?.Invoke(value);

    private static Error WithFindings(Error error, Seq<Finding> findings)
        => findings.IsEmpty ? error : Fault.Contextualize(error, error.Reasons<RhinoReason>().Head.IfNone(RhinoReason.Declined), findings);
}
