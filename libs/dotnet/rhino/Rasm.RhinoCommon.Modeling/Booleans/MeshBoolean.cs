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
        => Products.OnGeometry(meshes.Held, (Cutting.CompleteOpenCuts, Native.Available, Operation == SetOperation.Split) switch {
            (false, _, _) => Managed(conditions, meshes),
            (true, true, _) => Completed(conditions, meshes),
            (true, false, true) => Split(conditions, meshes),
            (true, false, false) => IO.fail<MeshBooleanShapes>(Fault.Of(RhinoReason.Unavailable, (Operation, Cutting))),
        });

    private IO<MeshBooleanShapes> Managed(Conditions conditions, Operands<Mesh> meshes)
        => (from options in Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections })
            from answered in Operation.Map(
                union: IO.lift(() => (Meshes: Mesh.CreateBooleanUnion(meshes.All, options, out Result result, out int[][] map), Result: result, Map: map)),
                intersection: IO.lift(() => (Meshes: Mesh.CreateBooleanIntersection(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)),
                difference: IO.lift(() => (Meshes: Mesh.CreateBooleanDifference(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)),
                split: IO.lift(() => (Meshes: Mesh.CreateBooleanSplit(meshes.First, meshes.Second, options, out Result result, out int[][] map), Result: result, Map: map)))
            from held in Products.Acquired(IO.pure(Conversions.Rows(answered.Meshes)))
            from ended in IO.lift(answered.Result.ToFin(Operation))
            from rows in Operands<Mesh>.Mapped(() => (answered.Meshes, answered.Map))
            select new MeshBooleanShapes(rows.Map(static row => row.Piece).Strict()) {
                Sources = rows.Map(static row => row.From).Strict(),
                Open = toSeq(options.OpenResults ?? []),
                Unmerged = toSeq(options.UnmergedResultPairs ?? []).Map(static pair => (pair.I, pair.J)).Strict(),
                Failed = toSeq(options.FailedInputPairs ?? []).Map(static pair => (pair.I, pair.J)).Strict(),
                OpenCutEnds = toSeq(options.OpenCutEnds ?? []),
            }).BracketFail();

    private IO<MeshBooleanShapes> Split(Conditions conditions, Operands<Mesh> meshes)
        => (from rows in Products.Each(meshes.First.Map((first, index) =>
                    from options in Cutting.Options(conditions, static () => new MeshSplitOptions())
                    from pieces in Products.Acquired(Products.Many(() => first.Split(meshes.Second, options), required: false))
                    select (Pieces: pieces, Ends: toSeq(options.OpenCutEnds ?? []), Index: index))
                .Strict())
            select new MeshBooleanShapes(rows.Bind(static row => row.Pieces).Strict()) {
                Sources = rows.Bind(static row => row.Pieces.Map(_ => Seq(row.Index))).Strict(),
                OpenCutEnds = rows.Bind(static row => row.Ends).Strict(),
            }).BracketFail();

    private unsafe IO<MeshBooleanShapes> Completed(Conditions conditions, Operands<Mesh> meshes)
        => (from made in use(static () => new SimpleArrayMeshPointer())
            from shapes in (from facts in IO.env.Bind(environment => IO.lift(() => Native.Cancelable(environment.Token, cancellation =>
                                Native.Rows<rasm_rhino_mesh_boolean_fact, rasm_rhino_mesh_boolean_fact>(Operation, static fact => fact, rows => Created(meshes, made, *rows, new() {
                                    kind = Operation.Map(
                                        union: rasm_rhino_mesh_boolean_kind.union,
                                        intersection: rasm_rhino_mesh_boolean_kind.intersection,
                                        difference: rasm_rhino_mesh_boolean_kind.difference,
                                        split: rasm_rhino_mesh_boolean_kind.split),
                                    completes_open_cuts = true,
                                    resolves_self_intersections = ResolveSelfIntersections,
                                    tolerance = conditions.Tolerances.MeshIntersection,
                                    overlap_tolerance = conditions.Tolerances.MeshIntersection,
                                    cancellation = cancellation,
                                }), meshes.First, meshes.Second))))
                            from held in Products.Acquired(Products.Many(made.ToNonConstArray, required: false))
                            from changed in IO.lift(Fault.Unless(!facts.Exists(static fact => fact.kind is rasm_rhino_mesh_boolean_fact_kind.unchanged), RhinoReason.Nothing, Operation))
                            select new MeshBooleanShapes(held) {
                                OpenCutEnds = facts.Filter(static fact => fact.kind is rasm_rhino_mesh_boolean_fact_kind.open_cut_end).Map(static fact => fact.point).Strict(),
                                Unmerged = facts.Filter(static fact => fact.kind is rasm_rhino_mesh_boolean_fact_kind.unmerged_pair).Map(static fact => (fact.first, fact.second)).Strict(),
                                Open = facts.Filter(static fact => fact.kind is rasm_rhino_mesh_boolean_fact_kind.open_result).Map(static fact => fact.first).Strict(),
                                Failed = facts.Filter(static fact => fact.kind is rasm_rhino_mesh_boolean_fact_kind.failed_pair).Map(static fact => (fact.first, fact.second)).Strict(),
                            }).BracketFail()
            select shapes).Bracket();

    private static unsafe rasm_rhino_status Created(Operands<Mesh> meshes, SimpleArrayMeshPointer made, rasm_rhino_rows rows, rasm_rhino_mesh_boolean boolean) {
        using SimpleArrayMeshPointer first = new();
        using SimpleArrayMeshPointer second = new();
        meshes.First.Iter(mesh => first.Add(mesh, asConst: true));
        meshes.Second.Iter(mesh => second.Add(mesh, asConst: true));
        return ModelingNative.rasm_rhino_mesh_boolean_create(
            (void*)first.ConstPointer(), meshes.Second.IsEmpty ? null : (void*)second.ConstPointer(), &boolean, (void*)made.NonConstPointer(), rows);
    }
}
