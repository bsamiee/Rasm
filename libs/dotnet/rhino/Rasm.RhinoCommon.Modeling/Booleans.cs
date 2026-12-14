using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new(static (first, second, options) => (Mesh.CreateBooleanUnion(first + second, options, out Result result, out int[][] map), result, map));
    public static readonly SetOperation Intersection = new(static (first, second, options) => (Mesh.CreateBooleanIntersection(first, second, options, out Result result, out int[][] map), result, map));
    public static readonly SetOperation Difference = new(static (first, second, options) => (Mesh.CreateBooleanDifference(first, second, options, out Result result, out int[][] map), result, map));
    public static readonly SetOperation Split = new(static (first, second, options) => (Mesh.CreateBooleanSplit(first, second, options, out Result result, out int[][] map), result, map));

    [UseDelegateFromConstructor]
    internal partial (Mesh[]? Meshes, Result Result, int[][]? Map) Meshes(Seq<Mesh> first, Seq<Mesh> second, MeshBooleanOptions options);
}

public sealed record Boolean<T>(SetOperation Operation, Seq<T> First, Seq<T> Second) where T : GeometryBase {
    internal IO<Seq<Grouped<T, int>>> Combined(IO<Seq<Grouped<T, int>>> union, IO<Seq<Grouped<T, int>>> intersection, IO<Seq<Grouped<T, int>>> difference)
        => Operation.Map(
            union: union,
            intersection: intersection,
            difference: difference,
            split: from outside in difference from inside in intersection select outside + inside);
}

public sealed record Grouped<T, TFrom>(T Value, Seq<TFrom> From);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Booleans {

    // --- [SOLIDS]

    public static IO<Seq<Grouped<Brep, int>>> Solid(Tolerances tolerances, Boolean<Brep> operation, bool manifoldOnly)
        => operation.Operation.Map(
            union: Mapped(() => (Brep.CreateBooleanUnionWithIndexMap(operation.First + operation.Second, tolerances.Absolute, manifoldOnly, out int[][] map), map)),
            intersection: PerFirst(operation.First, first => Products.Many(() => Brep.CreateBooleanIntersection([first], operation.Second, tolerances.Absolute, manifoldOnly), required: false)),
            difference: Mapped(() => (Brep.CreateBooleanDifferenceWithIndexMap(operation.First, operation.Second, tolerances.Absolute, manifoldOnly, out int[]? owners), owners?.Select(static int[] (owner) => [owner]))),
            split: PerFirst(operation.First, first => Products.Many(() => Brep.CreateBooleanSplit([first], operation.Second, tolerances.Absolute))));

    public static IO<Seq<Grouped<Brep, int>>> Planar(Tolerances tolerances, Boolean<Brep> operation, Plane plane) {
        return operation.Combined(
            union: Products.Many(() => Brep.CreatePlanarUnion(operation.First + operation.Second, plane, tolerances.Absolute)).Map(regions => Covering(operation.First + operation.Second, regions)),
            intersection: Meet(
                operation.First,
                operation.Second,
                Products.Many(() => Brep.CreatePlanarUnion(operation.Second, plane, tolerances.Absolute), required: false),
                (first, region) => Products.Many(() => Brep.CreatePlanarIntersection(first, region, plane, tolerances.Absolute), required: false)),
            difference: PerFirst(operation.First, first => operation.Second.IsEmpty
                ? Products.Copied(first).Map(static copy => Seq(copy))
                : operation.Second.Tail.Fold(Remaining(first, operation.Second[0]), (held, cutter) =>
                    Products.Acquired(held).Bind(pieces => Products.Transfer(pieces.Map(piece => Remaining(piece, cutter)))).Map(static cut => cut.Flatten()).Bracket())));

        IO<Seq<Brep>> Remaining(Brep piece, Brep cutter) => Products.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerances.Absolute), required: false);
    }

    private static Seq<Grouped<Brep, int>> Covering(Seq<Brep> operands, Seq<Brep> regions) {
        ILookup<int, int> owners = operands.SelectMany(static (operand, input) => operand.Faces.Select(face => (Edge: operand.Edges[face.AdjacentEdges()[0]], Input: input)))
            .Select(static side => (At: side.Edge.PointAt(side.Edge.Domain.Mid), side.Input))
            .Select(side => (Region: Enumerable.Range(0, regions.Count).MinBy(region => regions[region].ClosestPoint(side.At).DistanceTo(side.At)), side.Input))
            .Distinct().ToLookup(static side => side.Region, static side => side.Input);
        return regions.Map((region, index) => new Grouped<Brep, int>(region, toSeq(owners[index]).Strict())).Strict();
    }

    // --- [MESHES]

    public static IO<(Seq<Grouped<Mesh, int>> Groups, MeshBooleanOptions Report)> Meshes(Tolerances tolerances, Boolean<Mesh> operation, Func<MeshBooleanOptions> options)
        => (from report in MeshTopology.Configured(tolerances, options, None)
            from answered in IO.lift(() => operation.Operation.Meshes(operation.First, operation.Second, report))
            from held in Products.Acquired(IO.pure(Conversions.Rows(answered.Meshes)))
            from ended in IO.lift(Results.Ended(answered.Result))
            from groups in Mapped(() => (answered.Meshes, answered.Map))
            select (groups, report)).BracketFail();

    // --- [CURVES]

    public static IO<Seq<Grouped<Curve, int>>> Curves(Tolerances tolerances, Boolean<Curve> operation)
        => operation.Combined(
            union: United(tolerances, operation.First + operation.Second),
            intersection: Meet(
                operation.First,
                operation.Second,
                (from regions in United(tolerances, operation.Second)
                 from held in Products.Acquired(IO.pure(regions.Map(static region => region.Value).Strict()))
                 from owned in IO.lift(Products.Each(regions, static (region, index) => Fault.Unless(!region.From.IsEmpty, RhinoReason.Missing, region.From, index)))
                 select held).BracketFail(),
                (first, outer) => Products.Many(() => Curve.CreateBooleanIntersection(first, outer, tolerances.Absolute), required: false)),
            difference: PerFirst(operation.First, first => Products.Many(() => Curve.CreateBooleanDifference(first, operation.Second, tolerances.Absolute), required: false)));

    public static IO<Seq<Grouped<Seq<Curve>, int>>> Regions(Tolerances tolerances, Seq<Curve> curves, Plane plane, Seq<Point3d> points, bool combineRegions)
        => (from regions in use(Products.Of(() => Curve.CreateBooleanRegions(curves, plane, points, combineRegions, tolerances.Absolute)))
            from shapes in Products.Transfer(toSeq(Range(0, regions.RegionCount)).Map(index => Products.Many(() => regions.RegionCurves(index), required: false)))
            let owners = Enumerable.Range(0, regions.PointCount).ToLookup(regions.RegionPointIndex)
            select shapes.Map((shape, index) => new Grouped<Seq<Curve>, int>(shape, toSeq(owners[index]))).Strict()).Bracket();

    private static IO<Seq<Grouped<Curve, int>>> United(Tolerances tolerances, Seq<Curve> curves)
        => from united in Products.Many(() => (Curve.CreateBooleanUnion(curves, tolerances.Absolute, out int[] key), key), required: false)
           let owners = united.Out.Select(static (owner, input) => (Owner: owner, Input: input)).ToLookup(static entry => entry.Owner, static entry => entry.Input)
           select united.Values.Map((region, index) => new Grouped<Curve, int>(region, toSeq(owners[index]))).Strict();

    // --- [OPERANDS]

    private static IO<Seq<Grouped<T, int>>> Mapped<T>(Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => (from answered in Products.Many(() => call(), required: false, member, line)
            from rows in Products.Acquired(IO.pure(answered.Values))
            from map in IO.lift(Conversions.Required(answered.Out, member: member, line: line))
            let inputs = toSeq(map).Strict()
            from paired in IO.lift(Fault.Unless(inputs.Count == rows.Count, RhinoReason.Mismatched, (inputs.Count, rows.Count)))
            select rows.Zip(inputs, static (row, owners) => new Grouped<T, int>(row, toSeq(owners))).Strict()).BracketFail();

    private static IO<Seq<Grouped<T, int>>> PerFirst<T>(Seq<T> first, Func<T, IO<Seq<T>>> step) where T : GeometryBase
        => Products.Transfer(first.Map(step))
            .Map(static groups => groups.Map(static (pieces, index) => pieces.Map(piece => new Grouped<T, int>(piece, [index]))).Flatten().Strict());

    private static IO<Seq<Grouped<T, int>>> Meet<T>(Seq<T> first, Seq<T> second, IO<Seq<T>> union, Func<T, T, IO<Seq<T>>> binary) where T : GeometryBase
        => (second.Count > 1 ? Products.Acquired(union) : IO.pure(second))
            .Bind(pieces => PerFirst(first, operand => Products.Transfer(pieces.Map(piece => binary(operand, piece))).Map(static rows => rows.Flatten()))).Bracket();
}
