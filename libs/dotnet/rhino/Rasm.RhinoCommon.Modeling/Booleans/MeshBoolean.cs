using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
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
        => Calls.OnGeometry(meshes.Held,
            IO.lift(() => (
                    Options: Cutting.SplitAtCoplanar is not HostSetting.Kept || Cutting.CreateNgons is not HostSetting.Kept,
                    Cutting.CompleteOpenCuts,
                    Split: Operation == SetOperation.Split))
                .Bind(state => state switch {
                    (true, _, true) when !ResolveSelfIntersections => Split(conditions, meshes),
                    (true, _, _) => IO.fail<MeshBooleanShapes>(Fault.Of(RhinoReason.Unsupported, (Operation, Cutting, ResolveSelfIntersections))),
                    (false, false, _) => Managed(conditions, meshes),
                    (false, true, _) when Native.Available => Completed(conditions, meshes),
                    (false, true, true) when !ResolveSelfIntersections => Split(conditions, meshes),
                    (false, true, _) => IO.fail<MeshBooleanShapes>(Fault.Of(RhinoReason.Unavailable, (Operation, Cutting, ResolveSelfIntersections))),
                }));

    private IO<MeshBooleanShapes> Managed(Conditions conditions, Operands<Mesh> meshes)
        => (from options in Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections })
            from answered in Operation.Map(
                union: IO.lift(() => (Meshes: Mesh.CreateBooleanUnion(meshes.All, options, out Result result, out int[][] map), Result: result, Map: map)),
                intersection: IO.lift(() => (
                    Meshes: Mesh.CreateBooleanIntersection(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)),
                difference: IO.lift(() => (
                    Meshes: Mesh.CreateBooleanDifference(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)),
                split: IO.lift(() => (Meshes: Mesh.CreateBooleanSplit(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)))
            from ended in IO.lift(answered.Result.ToFin(Operation)
                .MapFail(error => Conversions.Rows(answered.Meshes).Iter(static mesh => mesh.Dispose()).Return(error)))
            from result in Operands<Mesh>.Mapped(() => (answered.Meshes, answered.Map))
            select new MeshBooleanShapes(result.Values) {
                Sources = result.Sources,
                Findings = Conversions.Present(options.TextLog.ToString()).Map(static Finding (text) => new Finding.Log(text)).ToSeq(),
                Open = toSeq(options.OpenResults ?? []),
                Unmerged = toSeq(options.UnmergedResultPairs ?? []).Map(static pair => (pair.I, pair.J)).Strict(),
                Failed = toSeq(options.FailedInputPairs ?? []).Map(static pair => (pair.I, pair.J)).Strict(),
                OpenCutEnds = toSeq(options.OpenCutEnds ?? []),
            }).Bracket();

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
            from facts in IO.lift(() => Native.Cancelable(cancellation => Native.Rows<rhino_mesh_boolean_fact, rhino_mesh_boolean_fact>(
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
                meshes.Second), token))
            let report = facts.ToLookup(static fact => fact.kind)
            let sources = report[rhino_mesh_boolean_fact_kind.contributor].ToLookup(static fact => fact.first, static fact => fact.second)
            from shapes in (from held in Scopes.Acquired(Calls.Many(made.ToNonConstArray, minimum: 0))
                            from changed in IO.lift(Fault.Unless(!report.Contains(rhino_mesh_boolean_fact_kind.unchanged), RhinoReason.Nothing, Operation))
                            select new MeshBooleanShapes(held) {
                                Sources = held.Map((_, index) => toSeq(sources[index]).Strict()).Strict(),
                                OpenCutEnds = toSeq(report[rhino_mesh_boolean_fact_kind.open_cut_end]).Map(static fact => fact.point).Strict(),
                                Unmerged = toSeq(report[rhino_mesh_boolean_fact_kind.unmerged_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                                Open = toSeq(report[rhino_mesh_boolean_fact_kind.open_result]).Map(static fact => fact.first).Strict(),
                                Failed = toSeq(report[rhino_mesh_boolean_fact_kind.failed_pair]).Map(static fact => (fact.first, fact.second)).Strict(),
                            }).BracketFail()
            select shapes).Bracket();

    private static IO<SimpleArrayMeshPointer> Pointed(Seq<Mesh> meshes)
        => use(static () => new SimpleArrayMeshPointer()).Bind(array => IO.lift(() => meshes.Iter(mesh => array.Add(mesh, asConst: true))).Map(_ => array));
}
