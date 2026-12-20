using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Commands;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshBooleanShapes(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Seq<int> Open { get; init; }

    public Seq<(int First, int Second)> Unmerged { get; init; }

    public Seq<(int First, int Second)> Failed { get; init; }

    public Seq<Point3d> OpenCutEnds { get; init; }
}

public sealed record MeshBoolean(SetOperation Operation) : IOperation<Operands<Mesh>, MeshBooleanShapes> {
    public MeshCutting Cutting { get; init; } = new();

    public bool ResolveSelfIntersections { get; init; }

    public IO<MeshBooleanShapes> Run(Conditions conditions, Operands<Mesh> meshes)
        => Calls.OnGeometry(meshes.Held, unitIO.Bind(_ => (
            Cutting.SplitAtCoplanar is HostSetting.Kept && Cutting.CreateNgons is HostSetting.Kept, Cutting.CompleteOpenCuts) switch {
                (true, true) when Native.Available => Completed(conditions, meshes),
                (true, false) => Managed(conditions, meshes),
                _ when Operation == SetOperation.Split && !ResolveSelfIntersections => Split(conditions, meshes),
                _ => IO.fail<MeshBooleanShapes>(Fault.Of(RhinoReason.Unsupported, this)),
            }));

    private IO<MeshBooleanShapes> Managed(Conditions conditions, Operands<Mesh> meshes)
        => Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections }).Bind(options =>
            (from answer in Shapes.Captured(Operation.Map<Func<(Mesh[] Meshes, Result Result, int[][] Map)>>(
                 union: () => (Mesh.CreateBooleanUnion(meshes.All, options, out Result result, out int[][] map), result, map),
                 intersection: () => (Mesh.CreateBooleanIntersection(meshes.First, meshes.Second, options, out Result result, out int[][] map), result, map),
                 difference: () => (Mesh.CreateBooleanDifference(meshes.First, meshes.Second, options, out Result result, out int[][] map), result, map),
                 split: () => (Mesh.CreateBooleanSplit(meshes.First, meshes.Second, options, out Result result, out int[][] map), result, map)), static made => made.Meshes ?? [])
             let openCutEnds = Conversions.Rows(options.OpenCutEnds)
             let diagnostics = Diagnostics(openCutEnds, Conversions.Present(options.TextLog.ToString()))
             from ended in IO.lift(answer.Result.ToFin(Operation).MapFail(error => WithFindings(error, diagnostics)))
             from pieces in Calls.Many(() => answer.Meshes, minimum: 0)
             from sources in IO.lift(Shapes<Mesh>.Owners(answer.Map, pieces.Count))
             let shapes = new MeshBooleanShapes(pieces) {
                 Sources = sources,
                 Open = Conversions.Rows(options.OpenResults),
                 Unmerged = Conversions.Rows(options.UnmergedResultPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 Failed = Conversions.Rows(options.FailedInputPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                 OpenCutEnds = openCutEnds,
             }
             select shapes with { Findings = diagnostics + shapes.Unused(meshes.All.Count) }).BracketFail()).Bracket();

    private IO<MeshBooleanShapes> Split(Conditions conditions, Operands<Mesh> meshes) {
        MeshCut.ByMeshes cut = new(meshes.Second) { Cutting = Cutting };
        return Scopes.Transfer(meshes.First.Map(mesh => cut.Run(conditions, mesh)))
            .Map(static rows => Shapes<Mesh>.Sourced(rows.Map(static row => row.Values), made => new MeshBooleanShapes(made) {
                OpenCutEnds = rows.Bind(static row => row.OpenCutEnds).Strict(),
                Findings = rows.Bind(static row => row.Findings).Strict(),
            }));
    }

    private unsafe IO<MeshBooleanShapes> Completed(Conditions conditions, Operands<Mesh> meshes)
        => (from first in Pointed(meshes.First)
            from second in Pointed(meshes.Second)
            from made in use(static () => new SimpleArrayMeshPointer())
            from token in cancelToken
            let read = Shapes.Captured(() => (
                Facts: Native.Cancelable(cancellation => Native.Rows<rhino_mesh_boolean_fact, rhino_mesh_boolean_fact>(
                    Operation,
                    static fact => fact,
                    rows => {
                        rhino_mesh_boolean request = new() {
                            kind = Operation.Map(
                                union: rhino_mesh_boolean_kind.union,
                                intersection: rhino_mesh_boolean_kind.intersection,
                                difference: rhino_mesh_boolean_kind.difference,
                                split: rhino_mesh_boolean_kind.split),
                            completes_open_cuts = true,
                            resolves_self_intersections = ResolveSelfIntersections,
                            tolerance = conditions.Tolerances.MeshIntersection,
                            overlap_tolerance = conditions.Tolerances.MeshIntersection,
                            cancellation = cancellation,
                        };
                        return ModelingNative.rhino_mesh_boolean_create(
                            (void*)first.ConstPointer(), meshes.Second.IsEmpty ? null : (void*)second.ConstPointer(), &request, (void*)made.NonConstPointer(), *rows);
                    },
                    meshes.First,
                    meshes.Second), token), Meshes: made.ToNonConstArray()), static result => result.Meshes ?? [])
            from shapes in (from result in read
                            from facts in IO.lift(result.Facts.BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error))
                            let report = facts.ToLookup(static fact => fact.kind)
                            let openCutEnds = toSeq(report[rhino_mesh_boolean_fact_kind.open_cut_end]).Map(static fact => fact.point).Strict()
                            let diagnostics = Diagnostics(openCutEnds, None)
                            from accepted in IO.lift(Fault.Unless(!report.Contains(rhino_mesh_boolean_fact_kind.declined), RhinoReason.Declined, Operation)
                                .MapFail(error => WithFindings(error, diagnostics)))
                            from changed in IO.lift(Fault.Unless(!report.Contains(rhino_mesh_boolean_fact_kind.unchanged), RhinoReason.Nothing, Operation)
                                .MapFail(error => WithFindings(error, diagnostics)))
                            from held in Calls.Many(() => result.Meshes, minimum: 0)
                            let sources = report[rhino_mesh_boolean_fact_kind.contributor].ToLookup(static fact => fact.first, static fact => fact.second)
                            let built = new MeshBooleanShapes(held) {
                                Sources = held.Map((_, index) => toSeq(sources[index]).Strict()).Strict(),
                                OpenCutEnds = openCutEnds,
                                Unmerged = toSeq(report[rhino_mesh_boolean_fact_kind.unmerged_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                                Open = toSeq(report[rhino_mesh_boolean_fact_kind.open_result]).Map(static fact => fact.first).Strict(),
                                Failed = toSeq(report[rhino_mesh_boolean_fact_kind.failed_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                            }
                            select built with { Findings = diagnostics + built.Unused(meshes.All.Count) }).BracketFail()
            select shapes).Bracket();

    private static Seq<Finding> Diagnostics(Seq<Point3d> openCutEnds, Option<string> log)
        => log.Map(static Finding (text) => new Finding.Log(text)).ToSeq() + Finding.Locations((DefectKind.BadIntersections, openCutEnds));

    private static Error WithFindings(Error error, Seq<Finding> findings)
        => findings.IsEmpty ? error : Fault.Contextualize(error, error is Fault<RhinoReason> fault ? fault.Reason.IfNone(RhinoReason.Declined) : RhinoReason.Declined, findings);

    private static IO<SimpleArrayMeshPointer> Pointed(Seq<Mesh> meshes)
        => use(static () => new SimpleArrayMeshPointer()).Bind(array => IO.lift(() => meshes.Iter(mesh => array.Add(mesh, asConst: true))).Map(_ => array));
}
