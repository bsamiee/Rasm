using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SolidBoolean(SetOperation Operation) : IOperation<Operands<Brep>, Shapes<Brep>> {
    public bool ManifoldOnly { get; init; } = true;
    public bool Prepare { get; init; }
    public Option<Plane> Planar { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Operands<Brep> operands)
        => Calls.OnGeometry(operands.Held, (
            from allowed in IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            from inputs in Prepare
                ? Scopes.Acquired(new BrepEdit.PrepareForBooleans().Run(conditions, operands.All))
                    .Map(copies => new Operands<Brep>(copies.Values.Take(operands.First.Count), copies.Values.Skip(operands.First.Count)))
                : IO.pure(operands)
            let tolerance = conditions.Tolerances.Absolute
            from made in Planar.Match(
                Some: plane => Operation.Combined(
                    union: Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(inputs.All, plane, tolerance)))
                        .Bind(regions => IO.lift(Covered(tolerance, inputs.All, regions))).BracketFail(),
                    intersection: inputs.Meet(
                        Calls.Many(() => Brep.CreatePlanarUnion(inputs.Others, plane, tolerance), minimum: 0),
                        (first, region) => Calls.Many(() => Brep.CreatePlanarIntersection(first, region, plane, tolerance), minimum: 0)),
                    difference: inputs.PerFirst(first => inputs.Others.IsEmpty
                        ? Calls.Copied(first).Map(static copy => Seq(copy))
                        : Shapes.Successive(Seq(first), inputs.Others, (pieces, cutter) =>
                            Scopes.Transfer(pieces.Map(piece => Calls.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerance), minimum: 0)))
                                .Map(static cut => cut.Flatten().Strict()), static prior => prior.AsEnumerable()))),
                None: () => Operation.Map(
                    union: Shapes<Brep>.Mapped(() => (Brep.CreateBooleanUnionWithIndexMap(inputs.All, tolerance, ManifoldOnly, out int[][] map), map))
                        | @catch(static error => error.Only(RhinoReason.Missing),
                            _ => Diagnosed(tolerance, inputs.All)),
                    intersection: inputs.PerFirst(first => Calls.Many(() => Brep.CreateBooleanIntersection([first], inputs.Others, tolerance, ManifoldOnly), minimum: 0)),
                    difference: Shapes<Brep>.Mapped(() => (
                        Brep.CreateBooleanDifferenceWithIndexMap(inputs.First, inputs.Others, tolerance, ManifoldOnly, out int[]? owners),
                        owners?.Select(static int[] (owner) => [owner]))),
                    split: inputs.PerFirst(first => Calls.Many(() => Brep.CreateBooleanSplit([first], inputs.Others, tolerance)))))
            select made with { Findings = operands.Findings(Operation, made) }).Bracket());

    private static Fin<Shapes<Brep>> Covered(double tolerance, Seq<Brep> inputs, Seq<Brep> regions) {
        Seq<(int Index, Brep Brep, BoundingBox Bounds)> candidates = regions
            .Map(static (region, index) => (Index: index, Brep: region, Bounds: region.GetBoundingBox(accurate: true))).Strict();
        return from owners in Calls.Each(inputs, (operand, input) => Calls.Each(toSeq(operand.Faces), (face, _) =>
                   face.InteriorPoint().Bind(point => candidates.Find(row =>
                           row.Bounds.MinimumDistanceTo(point) <= tolerance && row.Brep.ClosestPoint(point, out Point3d _, out ComponentIndex _, out double _, out double _, tolerance, out Vector3d _))
                       .Map(row => (Region: row.Index, Input: input))
                       .ToFin(Fault.Of(RhinoReason.Missing, point, input)))))
               let byRegion = owners.Flatten().Distinct().ToLookup(static entry => entry.Region, static entry => entry.Input)
               select new Shapes<Brep>(regions) { Sources = regions.Map((_, index) => toSeq(byRegion[index]).Strict()).Strict() };
    }

    private IO<Shapes<Brep>> Diagnosed(double tolerance, Seq<Brep> breps)
        => (from answer in Scopes.Captured(() =>
                (Pieces: Brep.CreateBooleanUnion(breps, tolerance, ManifoldOnly, out Point3d[] naked, out Point3d[] bad, out Point3d[] nonManifold),
                    Naked: naked, Bad: bad, NonManifold: nonManifold), static result => result.Pieces ?? [])
            let findings = Finding.Locations((DefectKind.NakedEdges, Conversions.Rows(answer.Naked)), (DefectKind.BadIntersections, Conversions.Rows(answer.Bad)),
                (DefectKind.NonManifoldEdges, Conversions.Rows(answer.NonManifold)))
            from accepted in IO.lift(Fault.Unless(answer.Pieces is not null, RhinoReason.Declined, findings))
            from pieces in Calls.Many(() => answer.Pieces, minimum: 0)
            select new Shapes<Brep>(pieces) { Findings = findings }).BracketFail();
}
