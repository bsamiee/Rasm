using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Modeling.Meshes;
using Rhino.Commands;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();
}

public sealed record Boolean<T>(SetOperation Operation, Seq<T> First, Seq<T> Second) where T : GeometryBase {
    internal IO<Seq<Grouped<T, int>>> Combined(IO<Seq<Grouped<T, int>>> union, IO<Seq<Grouped<T, int>>> intersection, IO<Seq<Grouped<T, int>>> difference) =>
        Operation.Map(
            union: union,
            intersection: intersection,
            difference: difference,
            split: from outside in difference from inside in intersection select outside + inside);
}

public sealed record Grouped<T, TFrom>(T Value, Seq<TFrom> From);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Booleans {

    // --- [SOLIDS]

    public static IO<Seq<Grouped<Brep, int>>> Solid(Tolerances tolerances, Boolean<Brep> operation, bool manifoldOnly) =>
        operation.Operation.Map(
            union: Mapped(() => (Brep.CreateBooleanUnionWithIndexMap(operation.First + operation.Second, tolerances.Absolute, manifoldOnly, out int[][] map), map)),
            intersection: PerFirst(operation.First, first => Products.Many(() => Brep.CreateBooleanIntersection([first], operation.Second, tolerances.Absolute, manifoldOnly), required: false)),
            difference: Mapped(() => (Brep.CreateBooleanDifferenceWithIndexMap(operation.First, operation.Second, tolerances.Absolute, manifoldOnly, out int[]? owners), owners?.Select(static int[] (owner) => [owner]))),
            split: PerFirst(operation.First, first => Products.Many(() => Brep.CreateBooleanSplit([first], operation.Second, tolerances.Absolute), required: false)));

    public static IO<Seq<Grouped<Brep, int>>> Planar(Tolerances tolerances, Boolean<Brep> operation, Plane plane) =>
        operation.Combined(
            union: Products.Many(() => Brep.CreatePlanarUnion(operation.First + operation.Second, plane, tolerances.Absolute), required: false)
                .Map(regions => regions.Map(region => new Grouped<Brep, int>(region, toSeq(Range(0, operation.First.Count + operation.Second.Count)))).Strict()),
            intersection: Meet(
                operation.First,
                operation.Second,
                Products.Many(() => Brep.CreatePlanarUnion(operation.Second, plane, tolerances.Absolute), required: false),
                (first, region) => Products.Many(() => Brep.CreatePlanarIntersection(first, region, plane, tolerances.Absolute), required: false)),
            difference: PerFirst(operation.First, first => operation.Second.IsEmpty
                ? Products.Copied(first).Map(static copy => Seq(copy))
                : operation.Second.FoldM(Seq(first), (pieces, cutter) => Products.Each(pieces
                        .Map(piece => Products.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerances.Absolute), required: false)))
                        .Map(static cut => cut.Flatten()))
                    .As()));

    // --- [MESHES]

    public static IO<(Seq<Grouped<Mesh, int>> Groups, MeshBooleanOptions Report)> Meshes(Tolerances tolerances, Boolean<Mesh> operation, Func<MeshBooleanOptions> options) =>
        from report in MeshTopology.Configured(tolerances, options, None)
        from groups in operation.Operation.Map(
            union: Checked(() => (Mesh.CreateBooleanUnion(operation.First + operation.Second, report, out Result result, out int[][] map), result, map)),
            intersection: Checked(() => (Mesh.CreateBooleanIntersection(operation.First, operation.Second, report, out Result result, out int[][] map), result, map)),
            difference: Checked(() => (Mesh.CreateBooleanDifference(operation.First, operation.Second, report, out Result result, out int[][] map), result, map)),
            split: Checked(() => (Mesh.CreateBooleanSplit(operation.First, operation.Second, report, out Result result, out int[][] map), result, map)))
        select (groups, report);

    private static IO<Seq<Grouped<Mesh, int>>> Checked(Func<(Mesh[]? Meshes, Result Result, int[][]? Map)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) =>
        from answered in IO.lift(call)
        from ended in IO.lift(Results.Ended(answered.Result, member, line))
        from groups in Mapped(() => (answered.Meshes, answered.Map), member, line)
        select groups;

    // --- [CURVES]

    public static IO<Seq<Grouped<Curve, int>>> Curves(Tolerances tolerances, Boolean<Curve> operation) =>
        operation.Combined(
            union: United(tolerances, operation.First + operation.Second),
            intersection: Meet(
                operation.First,
                operation.Second,
                United(tolerances, operation.Second)
                    .Bind(static regions => IO.lift(Products.Each(regions, static (region, index) => Fault.Unless(!region.From.IsEmpty, RhinoReason.Missing, region.From, index).Map(_ => region.Value)))),
                (first, outer) => Products.Many(() => Curve.CreateBooleanIntersection(first, outer, tolerances.Absolute), required: false)),
            difference: PerFirst(operation.First, first => Products.Many(() => Curve.CreateBooleanDifference(first, operation.Second, tolerances.Absolute), required: false)));

    public static IO<Seq<Grouped<Seq<Curve>, int>>> Regions(Tolerances tolerances, Seq<Curve> curves, Plane plane, Seq<Point3d> points, bool combineRegions) =>
        from regions in use(Products.Of(() => Curve.CreateBooleanRegions(curves, plane, points, combineRegions, tolerances.Absolute)))
        from shapes in Products.Each(toSeq(Range(0, regions.RegionCount)).Map(index => Products.Many(() => regions.RegionCurves(index), required: false)))
        let owners = Enumerable.Range(0, regions.PointCount).ToLookup(regions.RegionPointIndex)
        select shapes.Map((shape, index) => new Grouped<Seq<Curve>, int>(shape, toSeq(owners[index]))).Strict();

    private static IO<Seq<Grouped<Curve, int>>> United(Tolerances tolerances, Seq<Curve> curves) =>
        from united in Products.Many(() => (Curve.CreateBooleanUnion(curves, tolerances.Absolute, out int[] key), key), required: false)
        let owners = united.Out.Select(static (owner, input) => (Owner: owner, Input: input)).ToLookup(static entry => entry.Owner, static entry => entry.Input)
        select united.Values.Map((region, index) => new Grouped<Curve, int>(region, toSeq(owners[index]))).Strict();

    // --- [OPERANDS]

    internal static IO<Seq<Grouped<T, int>>> Mapped<T>(Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase =>
        from answered in Products.Many(() => call(), required: false, member, line)
        from map in IO.lift(Conversions.Required(answered.Out, member: member, line: line))
        let inputs = toSeq(map).Strict()
        from paired in IO.lift(Fault.Unless(inputs.Count == answered.Values.Count, RhinoReason.Mismatched, (inputs.Count, answered.Values.Count)))
        select answered.Values.Zip(inputs, static (row, owners) => new Grouped<T, int>(row, toSeq(owners))).Strict();

    private static IO<Seq<Grouped<T, int>>> PerFirst<T>(Seq<T> first, Func<T, IO<Seq<T>>> step) =>
        Products.Each(first.Map((operand, index) => step(operand).Map(pieces => pieces.Map(piece => new Grouped<T, int>(piece, [index])))))
            .Map(static groups => groups.Flatten());

    private static IO<Seq<Grouped<T, int>>> Meet<T>(Seq<T> first, Seq<T> second, IO<Seq<T>> union, Func<T, T, IO<Seq<T>>> binary) =>
        from pieces in second.Count switch {
            0 => IO.pure(Seq<T>()),
            1 => IO.pure(second),
            _ => union,
        }
        from met in PerFirst(first, operand => Products.Each(pieces.Map(piece => binary(operand, piece))).Map(static met => met.Flatten()))
        select met;
}
