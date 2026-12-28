using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Commands;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Places count through the first set and on through the second. Meshes nothing reaches come back as copies")]
public sealed record MeshBoolean(SetOperation Operation) : IOperation<Operands<Mesh>, Shapes<Mesh>> {
    private sealed record Answer(Result Outcome, Seq<Mesh> Pieces, Seq<Seq<int>> Sources) {
        public Seq<int> Open { get; init; }

        public Seq<(int First, int Second)> Unmerged { get; init; }

        public Seq<(int First, int Second)> Failed { get; init; }

        public Seq<Finding> Findings { get; init; }
    }

    public MeshCutting Cutting { get; init; } = new();

    public bool ResolveSelfIntersections { get; init; }

    public Option<double> OverlapTolerance { get; init; }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Operands<Mesh> meshes) => Attempt(conditions, meshes).Bind(static made => made.Whole);

    [Description("Answers what Rhino made and refuses each mesh it could not combine, left apart or opened")]
    public IO<Shapes<Mesh>> Attempt(Conditions conditions, Operands<Mesh> meshes) => meshes.Detached(held => Combined(conditions, held));

    private IO<Shapes<Mesh>> Combined(Conditions conditions, Operands<Mesh> meshes)
        => unitIO.Bind(_ => (
            Cutting.SplitAtCoplanar is HostSetting.Kept && Cutting.CreateNgons is HostSetting.Kept, OverlapTolerance.IsNone) switch {
                _ when Operation != SetOperation.Union && meshes.Others.IsEmpty => Untouched(meshes),
                (true, _) when Native.Available => Completed(conditions, meshes),
                (true, true) when !Cutting.CompleteOpenCuts => Managed(conditions, meshes),
                (_, true) when Operation == SetOperation.Split && !ResolveSelfIntersections => Split(conditions, meshes),
                _ => IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.Unsupported, this)),
            });

    // --- [RESULTS]

    private IO<Shapes<Mesh>> Untouched(Operands<Mesh> meshes)
        => Scopes.Transfer(Operation.Map<Seq<Mesh>>(union: meshes.All, intersection: [], difference: meshes.First, split: meshes.First).Map(static mesh => Calls.Copied(mesh)))
            .Map(Shapes<Mesh>.Corresponding);

    private IO<Shapes<Mesh>> Settled(Operands<Mesh> meshes, Answer answer) {
        Seq<(Seq<int> At, Error Error)> refused = [
            .. answer.Failed.Map(static pair => (Seq(pair.First), Refusal([new Finding.FailedCutters([pair.Second])]))),
            .. answer.Unmerged.Bind(pair => Refused(pair.First, [new Finding.FailedCutters(From(pair.Second))])),
            .. answer.Pieces.Map(static (piece, index) => (Piece: piece, Index: index)).Filter(row => answer.Open.Exists(row.Index.Equals))
                .Bind(row => Refused(row.Index, Finding.Locations((DefectKind.NakedEdges, MeshBoundary.Traced(row.Piece).Map(static rim => rim.Outline[0]).Strict())))),
        ];
        return answer.Outcome switch {
            Result.Success => IO.pure(new Shapes<Mesh>(answer.Pieces) { Sources = answer.Sources, Refused = refused })
                .Map(made => made with { Findings = answer.Findings + made.Unused(meshes.All.Count) }),
            Result.Nothing => IO.lift(() => Calls.Disposed(answer.Pieces)).Bind(_ => Untouched(meshes)).Map(copies => copies with { Findings = answer.Findings }),
            Result.Cancel or Result.CancelModelessDialog => IO.fail<Shapes<Mesh>>(Errors.Cancelled),
            _ => IO.fail<Shapes<Mesh>>(Refusal(answer.Findings + refused.Bind(static row => row.Error.Findings))),
        };

        Seq<int> From(int piece) => answer.Sources.At(piece).IfNone([]);

        Seq<(Seq<int> At, Error Error)> Refused(int piece, Seq<Finding> findings) {
            Error error = Refusal(findings);
            return From(piece).Map(source => (Seq(source), error)).Strict();
        }

        static Error Refusal(Seq<Finding> findings) => Fault.Of(RhinoReason.Declined, findings);
    }

    // --- [CALLS]

    private IO<Shapes<Mesh>> Managed(Conditions conditions, Operands<Mesh> meshes)
        => Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections }).Bind(options =>
            (from answer in Scopes.Captured(Operation.Map<Func<(Mesh[] Meshes, Result Result, int[][] Map)>>(
                 union: () => (Mesh.CreateBooleanUnion(meshes.All, options, out Result result, out int[][] map), result, map),
                 intersection: () => (Mesh.CreateBooleanIntersection(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map),
                 difference: () => (Mesh.CreateBooleanDifference(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map),
                 split: () => (Mesh.CreateBooleanSplit(meshes.First, meshes.Others, options, out Result result, out int[][] map), result, map)), static made => made.Meshes ?? [])
             from complete in options.CancellationToken.Active
             from pieces in Calls.Many(() => answer.Meshes ?? [], minimum: 0)
             from sources in IO.lift(answer.Result is Result.Success && !pieces.IsEmpty ? Shapes.Owners(answer.Map, pieces.Count) : Seq<Seq<int>>())
             from settled in Settled(meshes, new(answer.Result, pieces, sources) {
                 Open = Conversions.Rows(options.OpenResults),
                 Unmerged = Conversions.Rows(options.UnmergedResultPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 Failed = Conversions.Rows(options.FailedInputPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 Findings = MeshCutting.Diagnostics(options),
             })
             select settled).BracketFail()).Bracket();

    private IO<Shapes<Mesh>> Split(Conditions conditions, Operands<Mesh> meshes) {
        MeshCut.ByMeshes cut = new(meshes.Others) { Cutting = Cutting };
        return Scopes.Transfer(meshes.First.Map((mesh, index) => Scopes.Transfer(cut.Run(conditions.Part(index, meshes.First.Count), mesh), made => made.Values.IsEmpty
                ? Calls.Copied(mesh).Map(copy => made with { Values = [copy] })
                : IO.pure(made))))
            .Map(static rows => Shapes<Mesh>.Sourced(rows.Map(static row => row.Values), static made => new Shapes<Mesh>(made)) with {
                Findings = rows.Bind(static row => row.Findings).Strict(),
            });
    }

    private IO<Shapes<Mesh>> Completed(Conditions conditions, Operands<Mesh> meshes)
        => (from token in cancelToken
            from answer in Scopes.Captured(
                () => Answered(conditions.Progress, meshes, new() {
                    kind = Operation.Map(
                        union: rhino_mesh_boolean_kind.union,
                        intersection: rhino_mesh_boolean_kind.intersection,
                        difference: rhino_mesh_boolean_kind.difference,
                        split: rhino_mesh_boolean_kind.split),
                    completes_open_cuts = Cutting.CompleteOpenCuts,
                    resolves_self_intersections = ResolveSelfIntersections,
                    overlap_tolerance = OverlapTolerance.IfNone(conditions.Tolerances.MeshIntersection),
                    tolerance = conditions.Tolerances.MeshIntersection,
                }, token),
                static made => made.Map(static held => held.Pieces).IfFail([]).AsEnumerable().Select(static row => row.Piece))
            from complete in token.Active
            from answered in IO.lift(answer)
            from outcome in IO.lift(Conversions.Known(answered.Outcome))
            let facts = answered.Facts.ToLookup(static fact => fact.kind)
            from settled in Settled(meshes, new(outcome switch {
                rhino_mesh_boolean_outcome.declined => Result.Failure,
                rhino_mesh_boolean_outcome.unchanged => Result.Nothing,
                rhino_mesh_boolean_outcome.changed => Result.Success,
            }, answered.Pieces.Map(static row => row.Piece).Strict(), answered.Pieces.Map(static row => row.Sources).Strict()) {
                Open = answered.Pieces.Map(static (row, index) => Conversions.Present(row.Open, index)).Somes().Strict(),
                Unmerged = toSeq(facts[rhino_mesh_boolean_fact_kind.unmerged_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                Failed = toSeq(facts[rhino_mesh_boolean_fact_kind.failed_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                Findings = MeshCutting.Diagnostics(
                    toSeq(facts[rhino_mesh_boolean_fact_kind.open_cut_end]).Map(static fact => fact.point).Strict(), answered.Log.Head.Bind(static text => Conversions.Present(text))),
            })
            select settled).BracketFail();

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
}
