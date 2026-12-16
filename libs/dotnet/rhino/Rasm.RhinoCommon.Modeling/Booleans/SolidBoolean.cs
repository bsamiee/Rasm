using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();

    internal IO<Shapes<T>> Combined<T>(IO<Shapes<T>> union, IO<Shapes<T>> intersection, IO<Shapes<T>> difference) where T : GeometryBase
        => Map(
            union: union,
            intersection: intersection,
            difference: difference,
            split: (from outside in Products.Acquired(difference)
                    from inside in intersection
                    select new Shapes<T>(outside.Values + inside.Values) { Sources = outside.Sources + inside.Sources }).BracketFail());
}

public sealed record Operands<T>(Seq<T> First, Seq<T> Second = default) where T : GeometryBase {
    internal Seq<T> All => First + Second;
    internal Seq<GeometryBase> Held => [.. First, .. Second];

    internal IO<Shapes<T>> PerFirst(Func<T, IO<Seq<T>>> step)
        => Products.Transfer(First.Map(step)).Map(static groups => Shapes<T>.Sourced(groups, static pieces => new Shapes<T>(pieces)));

    internal IO<Shapes<T>> Meet(IO<Seq<T>> union, Func<T, T, IO<Seq<T>>> binary)
        => (Second.Count > 1 ? Products.Acquired(union) : IO.pure(Second))
            .Bind(regions => PerFirst(operand => Products.Transfer(regions.Map(region => binary(operand, region))).Map(static rows => rows.Flatten().Strict())))
            .Bracket();

    internal static IO<Shapes<T>> Mapped(Func<(T[]? Rows, IEnumerable<int[]>? Map)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from answered in Products.Many(() => call(), minimum: 0, member, line)
            from rows in Products.Acquired(IO.pure(answered.Values))
            from map in IO.lift(Conversions.Required(answered.Out, member: member, line: line))
            let inputs = toSeq(map).Map(static owners => toSeq(owners)).Strict()
            from paired in IO.lift(Fault.Unless(inputs.Count == rows.Count, RhinoReason.Mismatched, (Inputs: inputs.Count, Rows: rows.Count)))
            select new Shapes<T>(rows) { Sources = inputs }).BracketFail();
}

public sealed record SolidBoolean(SetOperation Operation) : IOperation<Operands<Brep>, Shapes<Brep>> {
    public bool ManifoldOnly { get; init; } = true;
    public bool Prepare { get; init; }
    public Option<Plane> Planar { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Operands<Brep> operands)
        => Products.OnGeometry(operands.Held, (
            from allowed in IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            from inputs in (Prepare
                ? Products.Acquired(Products.Transfer(operands.All.Map(operand =>
                    new BrepEdit.PrepareForBooleans().Run(conditions, operand).Bind(static made => made.Only))))
                    .Map(copies => new Operands<Brep>(copies.Take(operands.First.Count), copies.Skip(operands.First.Count)))
                : IO.pure(operands))
            let tolerance = conditions.Tolerances.Absolute
            from made in Planar.Match(
                Some: plane => Operation.Combined(
                    union: Products.Acquired(Products.Many(() => Brep.CreatePlanarUnion(inputs.All, plane, tolerance)))
                        .Bind(regions => IO.lift(Covered(tolerance, inputs.All, regions))).BracketFail(),
                    intersection: inputs.Meet(
                        Products.Many(() => Brep.CreatePlanarUnion(inputs.Second, plane, tolerance), minimum: 0),
                        (first, region) => Products.Many(() => Brep.CreatePlanarIntersection(first, region, plane, tolerance), minimum: 0)),
                    difference: inputs.PerFirst(first => inputs.Second.IsEmpty
                        ? Products.Copied(first).Map(static copy => Seq(copy))
                        : inputs.Second.FoldM(Seq(first), (Seq<Brep> pieces, Brep cutter) => Differenced(first, pieces, cutter, plane, tolerance)))),
                None: () => Operation.Map(
                    union: Operands<Brep>.Mapped(() => (Brep.CreateBooleanUnionWithIndexMap(inputs.All, tolerance, ManifoldOnly, out int[][] map), map))
                        | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                            _ => Diagnosed(tolerance, inputs.All)),
                    intersection: inputs.PerFirst(first => Products.Many(() => Brep.CreateBooleanIntersection([first], inputs.Second, tolerance, ManifoldOnly), minimum: 0)),
                    difference: Operands<Brep>.Mapped(() => (
                        Brep.CreateBooleanDifferenceWithIndexMap(inputs.First, inputs.Second, tolerance, ManifoldOnly, out int[]? owners),
                        owners?.Select(static int[] (owner) => [owner]))),
                    split: inputs.PerFirst(first => Products.Many(() => Brep.CreateBooleanSplit([first], inputs.Second, tolerance)))))
            select made with { Findings = made.Unused(Operation == SetOperation.Union ? operands.All.Count : operands.First.Count) }).Bracket());

    private static Fin<Shapes<Brep>> Covered(double tolerance, Seq<Brep> inputs, Seq<Brep> regions) {
        Seq<(int Index, Brep Brep, BoundingBox Bounds)> candidates = regions.Map(static (region, index) => (Index: index, Brep: region, Bounds: region.GetBoundingBox(accurate: true))).Strict();
        return from owners in Products.Each(inputs, (operand, input) => Products.Each(toSeq(operand.Faces), (face, _) =>
                   face.InteriorPoint().Bind(point => candidates.Find(row =>
                           row.Bounds.ClosestPoint(point).DistanceTo(point) <= tolerance && row.Brep.ClosestPoint(point).DistanceTo(point) <= tolerance)
                       .Map(row => (Region: row.Index, Input: input))
                       .ToFin(Fault.Of(RhinoReason.Missing, point, input)))))
               let byRegion = owners.Flatten().Distinct().ToLookup(static entry => entry.Region, static entry => entry.Input)
               select new Shapes<Brep>(regions) { Sources = regions.Map((_, index) => toSeq(byRegion[index]).Strict()).Strict() };
    }

    private static IO<Seq<Brep>> Differenced(Brep first, Seq<Brep> pieces, Brep cutter, Plane plane, double tolerance)
        => (from previous in Products.Acquired(IO.pure(pieces.Filter((Brep piece) => !ReferenceEquals(piece, first))))
            from cut in Products.Transfer(pieces.Map((Brep piece) => Products.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerance), minimum: 0)))
            select cut.Flatten().Strict()).Bracket();

    private IO<Shapes<Brep>> Diagnosed(double tolerance, Seq<Brep> breps)
        => IO.lift(() => {
            Brep[] made = Brep.CreateBooleanUnion(breps, tolerance, ManifoldOnly, out Point3d[] naked, out Point3d[] bad, out Point3d[] nonManifold);
            Conversions.Rows(made).Iter(static piece => piece.Dispose());
            Seq<Finding> findings = Seq(
                    (Kind: DefectKind.NakedEdges, At: naked),
                    (Kind: DefectKind.BadIntersections, At: bad),
                    (Kind: DefectKind.NonManifoldEdges, At: nonManifold))
                .Filter(static row => row.At is { Length: > 0 })
                .Map(static Finding (row) => new Finding.Located(row.Kind, toSeq(row.At))).Strict();
            return Fin.Fail<Shapes<Brep>>(Fault.Of(RhinoReason.Declined, findings));
        });
}
