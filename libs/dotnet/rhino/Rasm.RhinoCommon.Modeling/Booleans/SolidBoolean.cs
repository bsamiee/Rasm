using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();

    internal IO<Seq<(T Piece, Seq<int> From)>> Combined<T>(IO<Seq<(T Piece, Seq<int> From)>> union, IO<Seq<(T Piece, Seq<int> From)>> intersection, IO<Seq<(T Piece, Seq<int> From)>> difference)
        => Map(
            union: union,
            intersection: intersection,
            difference: difference,
            split: from outside in difference
                   from inside in intersection
                   select outside + inside);
}

public sealed record Operands<T>(Seq<T> First, Seq<T> Second = default) where T : GeometryBase {
    internal Seq<T> All => First + Second;

    internal Seq<GeometryBase> Held => All.Map(static GeometryBase (operand) => operand).Strict();

    internal IO<Seq<(T Piece, Seq<int> From)>> PerFirst(Func<T, IO<Seq<T>>> step)
        => Products.Transfer(First.Map(step).Strict())
            .Map(static groups => groups.Map(static (pieces, index) => pieces.Map(piece => (Piece: piece, From: Seq(index)))).Flatten().Strict());

    internal IO<Seq<(T Piece, Seq<int> From)>> Meet(IO<Seq<T>> union, Func<T, T, IO<Seq<T>>> binary)
        => (Second.Count > 1 ? Products.Acquired(union) : IO.pure(Second))
            .Bind(regions => PerFirst(operand => Products.Transfer(regions.Map(region => binary(operand, region)).Strict()).Map(static rows => rows.Flatten().Strict())))
            .Bracket();

    internal static IO<Seq<(T Piece, Seq<int> From)>> Mapped(
        Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from answered in Products.Many(() => call(), required: false, member, line)
            from rows in Products.Acquired(IO.pure(answered.Values))
            from map in IO.lift(Conversions.Required(answered.Out, member: member, line: line))
            let inputs = toSeq(map).Map(static owners => toSeq(owners)).Strict()
            from paired in IO.lift(Fault.Unless(inputs.Count == rows.Count, RhinoReason.Mismatched, (Inputs: inputs.Count, Rows: rows.Count)))
            select rows.Zip(inputs, static (piece, owners) => (Piece: piece, From: owners)).Strict()).BracketFail();
}

public sealed record SolidBoolean(SetOperation Operation) : IOperation<Operands<Brep>, Shapes<Brep>> {
    public bool ManifoldOnly { get; init; } = true;

    public bool Prepare { get; init; }

    public Option<Plane> Planar { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Operands<Brep> operands)
        => Products.OnGeometry(operands.Held,
            from allowed in IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            from rows in iff(
                Prepare,
                Products.Transfer(operands.All.Map(operand => Prepared(operand, conditions.Tolerances.Angle)).Strict())
                    .Map(copies => new Operands<Brep>(copies.Take(operands.First.Count).Strict(), copies.Skip(operands.First.Count).Strict()))
                    .Bind(copies => Combined(conditions.Tolerances, copies).Ensuring(IO.lift(() => copies.All.Iter(static copy => copy.Dispose())))),
                Combined(conditions.Tolerances, operands)).As()
            let made = new Shapes<Brep>(rows.Map(static row => row.Piece).Strict()) { Sources = rows.Map(static row => row.From).Strict() }
            select made with {
                Findings = made.Unused(Operation.Map(union: operands.All.Count, intersection: operands.First.Count, difference: operands.First.Count, split: operands.First.Count)),
            });

    private static IO<Brep> Prepared(Brep operand, double angle)
        => Products.Acquired(Products.Copied(operand)).Bind(copy => Products.Accepted(() => copy.PrepareForBooleans(angle)).Map(_ => copy)).BracketFail();

    private IO<Seq<(Brep Piece, Seq<int> From)>> Combined(Tolerances tolerances, Operands<Brep> operands)
        => Planar
            .Map(plane => Operation.Combined(
                union: Products.Many(() => Brep.CreatePlanarUnion(operands.All, plane, tolerances.Absolute)).Map(regions => Covering(operands.All, regions)),
                intersection: operands.Meet(
                    Products.Many(() => Brep.CreatePlanarUnion(operands.Second, plane, tolerances.Absolute), required: false),
                    (first, region) => Products.Many(() => Brep.CreatePlanarIntersection(first, region, plane, tolerances.Absolute), required: false)),
                difference: operands.PerFirst(first => operands.Second.Head
                    .Map(cutter => operands.Second.Tail.Fold(
                        Remaining(first, cutter, plane, tolerances.Absolute),
                        (held, next) => Products.Acquired(held)
                            .Bind(pieces => Products.Transfer(pieces.Map(piece => Remaining(piece, next, plane, tolerances.Absolute)).Strict()))
                            .Map(static cut => cut.Flatten().Strict())
                            .Bracket()))
                    .IfNone(() => Products.Copied(first).Map(static copy => Seq(copy))))))
            .IfNone(() => Operation.Map(
                union: Operands<Brep>.Mapped(() => (Brep.CreateBooleanUnionWithIndexMap(operands.All, tolerances.Absolute, ManifoldOnly, out int[][] map), map))
                    | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                        _ => Diagnosed(tolerances, operands.All)),
                intersection: operands.PerFirst(first => Products.Many(() => Brep.CreateBooleanIntersection([first], operands.Second, tolerances.Absolute, ManifoldOnly), required: false)),
                difference: Operands<Brep>.Mapped(() => (
                    Brep.CreateBooleanDifferenceWithIndexMap(operands.First, operands.Second, tolerances.Absolute, ManifoldOnly, out int[]? owners),
                    owners?.Select(static int[] (owner) => [owner]))),
                split: operands.PerFirst(first => Products.Many(() => Brep.CreateBooleanSplit([first], operands.Second, tolerances.Absolute)))));

    private IO<Seq<(Brep Piece, Seq<int> From)>> Diagnosed(Tolerances tolerances, Seq<Brep> breps)
        => IO.lift(() => (
                Made: Brep.CreateBooleanUnion(breps, tolerances.Absolute, ManifoldOnly, out Point3d[] naked, out Point3d[] bad, out Point3d[] nonManifold),
                Findings: Seq((Kind: DefectKind.NakedEdges, At: toSeq(naked)), (Kind: DefectKind.BadIntersections, At: toSeq(bad)), (Kind: DefectKind.NonManifoldEdges, At: toSeq(nonManifold)))
                    .Filter(static row => !row.At.IsEmpty)
                    .Map(static row => (Finding)new Finding.Located(row.Kind, row.At))
                    .Strict()))
            .Bind(diagnosed => IO.lift(() => Conversions.Rows(diagnosed.Made).Iter(static made => made.Dispose()))
                .Bind(_ => IO.fail<Seq<(Brep Piece, Seq<int> From)>>(Fault.Of(RhinoReason.Declined, diagnosed.Findings))));

    private static IO<Seq<Brep>> Remaining(Brep piece, Brep cutter, Plane plane, double tolerance)
        => Products.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerance), required: false);

    private static Seq<(Brep Piece, Seq<int> From)> Covering(Seq<Brep> operands, Seq<Brep> regions) {
        ILookup<int, int> owners = operands
            .SelectMany(static (operand, input) => operand.Faces.Select(face => (Edge: operand.Edges[face.AdjacentEdges()[0]], Input: input)))
            .Select(static side => (At: side.Edge.PointAt(side.Edge.Domain.Mid), side.Input))
            .Select(side => (Region: Enumerable.Range(0, regions.Count).MinBy(region => regions[region].ClosestPoint(side.At).DistanceTo(side.At)), side.Input))
            .Distinct()
            .ToLookup(static side => side.Region, static side => side.Input);
        return regions.Map((region, index) => (Piece: region, From: toSeq(owners[index]).Strict())).Strict();
    }
}
