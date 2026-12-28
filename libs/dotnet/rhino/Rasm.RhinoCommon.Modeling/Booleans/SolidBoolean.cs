using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SolidBooleanShapes(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Seq<int>> Cutters { get; init; }

    internal static SolidBooleanShapes Together(params Seq<SolidBooleanShapes> parts)
        => new(parts.Bind(static part => part.Values).Strict()) {
            Sources = parts.Bind(static part => part.Sources).Strict(),
            Cutters = parts.Bind(static part => part.Cutters).Strict(),
            Findings = parts.Bind(static part => part.Findings).Strict(),
        };
}

public sealed record SolidBoolean(SetOperation Operation) : IOperation<Operands<Brep>, SolidBooleanShapes> {
    public bool ManifoldOnly { get; init; } = true;

    public bool Prepare { get; init; }

    public bool RaiseTolerance { get; init; } = true;

    public Option<Plane> Planar { get; init; }

    public IO<SolidBooleanShapes> Run(Conditions conditions, Operands<Brep> operands) {
        int count = Operation == SetOperation.Union ? operands.All.Count : operands.First.Count;
        return IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            >> Operations.Abandonable(operands.All, breps => (
                from cutters in breps.Skip(count).Map(static (brep, index) => (Brep: brep, Index: index))
                    .MapM(row => Ready(conditions, row.Brep) | @catch(error => IO.fail<Brep>(error.Indexed(row.Index))))
                from made in breps.Take(count).Usable(conditions, brep => Ready(conditions, brep), rows => Planar.Match(
                    Some: plane => Flat(conditions, plane, rows, cutters),
                    None: () => Solid(conditions, rows, cutters)))
                select made with { Findings = made.Findings + made.Unused(count) }).Bracket());
    }

    private IO<Brep> Ready(Conditions conditions, Brep brep)
        => from valid in IO.lift(() => Calls.Validated<Brep>(brep, nameof(SolidBoolean)))
           from manifold in IO.lift(() => !ManifoldOnly || valid.IsManifold
               ? Fin.Succ(unit)
               : Fault.Of(RhinoReason.Mismatched, Diagnosis.Located(conditions.Tolerances.Absolute, [valid], DefectKind.NonManifoldEdges)))
           from ready in Prepare ? Scopes.Acquired(new BrepEdit.Clean(BrepCleanup.PrepareForBooleans).Single(conditions, valid)) : IO.pure(valid)
           select ready;

    private static IO<SolidBooleanShapes> Separately(Conditions conditions, Seq<(int Source, Brep Brep)> rows, Func<(int Source, Brep Brep), IO<SolidBooleanShapes>> cut)
        => rows.Map(static row => (row.Source, Item: row)).Apart(conditions, row => Scopes.Acquired(cut(row)))
            .Map(static parts => SolidBooleanShapes.Together(parts.Made.Map(static part => part.Made).Strict()) with { Refusals = parts.Refused })
            .BracketFail();

    private static IO<SolidBooleanShapes> Both(IO<SolidBooleanShapes> outside, IO<SolidBooleanShapes> inside)
        => (from kept in Scopes.Acquired(outside)
            from shared in Scopes.Acquired(inside)
            select SolidBooleanShapes.Together(kept, shared)).BracketFail();

    // --- [SOLIDS]

    private IO<SolidBooleanShapes> Solid(Conditions conditions, Seq<(int Source, Brep Brep)> rows, Seq<Brep> cutters) {
        double tolerance = conditions.Tolerances.Absolute;
        Seq<int> sources = rows.Map(static row => row.Source).Strict();
        Seq<Brep> breps = rows.Map(static row => row.Brep).Strict();

        IO<SolidBooleanShapes> Outside((int Source, Brep Brep) row)
            => Alone(row.Source, () => BrepBooleans.Difference(owner: null, [row.Brep], cutters, tolerance, ManifoldOnly, stopOnFirstError: false, RaiseTolerance));

        IO<SolidBooleanShapes> Inside((int Source, Brep Brep) row)
            => Alone(row.Source, () => BrepBooleans.Intersection(owner: null, [row.Brep], cutters, tolerance, ManifoldOnly, stopOnFirstError: false, RaiseTolerance));

        return Operation.Map(
            union: Reported(sources, () => BrepBooleans.Union(owner: null, breps, tolerance, ManifoldOnly, stopOnFirstError: false, RaiseTolerance)),
            intersection: Separately(conditions, rows, Inside),
            difference: rows is [_] ? Separately(conditions, rows, Outside) : (
                from together in Scopes.Acquired(Reported(sources,
                    () => BrepBooleans.Difference(owner: null, breps, cutters, tolerance, ManifoldOnly, stopOnFirstError: false, tryLooserTolerance: false)))
                let failed = toHashSet(together.Refusals.Map(static refusal => refusal.Source))
                from alone in Scopes.Acquired(Separately(conditions, rows.Filter(row => failed.Contains(row.Source)).Strict(), Outside))
                select SolidBooleanShapes.Together(together, alone) with { Refusals = alone.Refusals }).BracketFail(),
            split: Separately(conditions, rows, row => Both(Outside(row), Inside(row))));
    }

    private static IO<SolidBooleanShapes> Alone(int source, Func<object> call)
        => Reported([source], call).Bind(static made => made.Refusals is [var refusal, ..] ? IO.fail<SolidBooleanShapes>(refusal.Error) : IO.pure(made));

    private static IO<SolidBooleanShapes> Reported(Seq<int> sources, Func<object> call)
        => (from answer in Scopes.Captured(() => BrepBooleans.Read(call(), sources), static answer => answer.Pieces.Map(static row => row.Brep).AsEnumerable())
            let faults = answer.Faults + answer.Pieces.Choose(static row => Calls.Validated<Brep>(row.Brep, nameof(SolidBoolean)).Match(
                Succ: static _ => Option<(Seq<int> Sources, Error Error)>.None,
                Fail: error => Some((row.Sources, Error: error))))
            let blamed = toHashSet(faults.Bind(static fault => fault.Sources))
            let sorted = answer.Pieces.Partition(row => row.Sources.ForAll(blamed.Contains))
            from dropped in IO.lift(() => Calls.Disposed(sorted.First.Map(static row => row.Brep)))
            let kept = sorted.Second.Strict()
            let settled = toHashSet(kept.Bind(static row => row.Sources))
            select new SolidBooleanShapes(kept.Map(static row => row.Brep).Strict()) {
                Sources = kept.Map(static row => row.Sources).Strict(),
                Cutters = kept.Map(static row => row.Cutters).Strict(),
                Refusals = sources.Filter(source => !settled.Contains(source)).Choose(source => Refused(faults, source)).Strict(),
                Findings = Conversions.Present<Finding>(answer.Raised, new Finding.ToleranceRaised(sources.Filter(settled.Contains).Strict())).ToSeq()
                    + faults.Filter(fault => !fault.Sources.IsEmpty && fault.Sources.ForAll(settled.Contains)).Bind(static fault => fault.Error.Findings).Strict(),
            }).BracketFail();

    private static Option<(int Source, Error Error)> Refused(Seq<(Seq<int> Sources, Error Error)> faults, int source) {
        Seq<(Seq<int> Sources, Error Error)> named = faults.Filter(fault => fault.Sources.Exists(source.Equals)).Strict();
        Seq<Error> told = (named.IsEmpty ? faults.Filter(static fault => fault.Sources.IsEmpty) : named).Map(static fault => fault.Error).Strict();
        return Conversions.Present(!told.IsEmpty, (source, Error.Many(told)));
    }

    // --- [PLANAR]

    private IO<SolidBooleanShapes> Flat(Conditions conditions, Plane plane, Seq<(int Source, Brep Brep)> rows, Seq<Brep> cutters) {
        double tolerance = conditions.Tolerances.Absolute;

        IO<SolidBooleanShapes> Outside((int Source, Brep Brep) row)
            => (cutters.IsEmpty
                ? Calls.Copied(row.Brep).Map(static copy => Seq(copy))
                : Shapes.Successive(Seq(row.Brep), cutters, (pieces, cutter) =>
                    Scopes.Transfer(pieces.Map(piece => Calls.Many(() => Brep.CreatePlanarDifference(piece, cutter, plane, tolerance), minimum: 0)))
                        .Map(static cut => cut.Flatten().Strict()), static prior => prior.AsEnumerable()))
                .Map(pieces => Owned(row.Source, pieces));

        return cutters.Count > 1 && Operation != SetOperation.Difference
            ? Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(cutters, plane, tolerance), minimum: 0)).Bind(Combined).Bracket()
            : Combined(cutters);

        IO<SolidBooleanShapes> Combined(Seq<Brep> regions) {
            IO<SolidBooleanShapes> Inside((int Source, Brep Brep) row)
                => Scopes.Transfer(regions.Map(region => Calls.Many(() => Brep.CreatePlanarIntersection(row.Brep, region, plane, tolerance), minimum: 0)))
                    .Map(pieces => Owned(row.Source, pieces.Flatten().Strict()));

            return Operation.Map(
                union: Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(rows.Map(static row => row.Brep), plane, tolerance)))
                    .Bind(made => IO.lift(() => Covered(tolerance, rows, made))).BracketFail(),
                intersection: Separately(conditions, rows, Inside),
                difference: Separately(conditions, rows, Outside),
                split: Separately(conditions, rows, row => Both(Outside(row), Inside(row))));
        }
    }

    private static SolidBooleanShapes Owned(int source, Seq<Brep> pieces) => new(pieces) { Sources = pieces.Map(_ => Seq(source)).Strict() };

    private static Fin<SolidBooleanShapes> Covered(double tolerance, Seq<(int Source, Brep Brep)> rows, Seq<Brep> regions) {
        Seq<(int Index, Brep Brep, BoundingBox Bounds)> candidates = regions
            .Map(static (region, index) => (Index: index, Brep: region, Bounds: region.GetBoundingBox(accurate: true))).Strict();
        return from owners in Calls.Each(rows, (row, _) => Calls.Each(toSeq(row.Brep.Faces), (face, _) =>
                   face.InteriorPoint().Bind(point => candidates.Find(held =>
                           held.Bounds.MinimumDistanceTo(point) <= tolerance && held.Brep.ClosestPoint(point, out Point3d _, out ComponentIndex _, out double _, out double _, tolerance, out Vector3d _))
                       .Map(held => (Region: held.Index, row.Source))
                       .ToFin(Fault.Of(RhinoReason.Missing, point, row.Source)))))
               let byRegion = owners.Flatten().Distinct().ToLookup(static entry => entry.Region, static entry => entry.Source)
               select new SolidBooleanShapes(regions) { Sources = regions.Map((_, index) => toSeq(byRegion[index]).Strict()).Strict() };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class BrepBooleans {
    private const string Owner = "Rhino.Geometry.BrepBoolean, RhinoCommon";
    private const string Report = "Rhino.Geometry.BrepBooleanResults, RhinoCommon";
    private const string Row = "Rhino.Geometry.BrepBooleanResult, RhinoCommon";
    private const string Rows = "Rhino.Geometry.BrepBooleanResult[], RhinoCommon";

    // --- [CALLS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    internal static extern object Union(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> breps, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    internal static extern object Intersection(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> firstSet, IEnumerable<Brep> secondSet, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    internal static extern object Difference(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> firstSet, IEnumerable<Brep> secondSet, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    // --- [REPORT]

    internal static (bool Raised, Seq<(Brep Brep, Seq<int> Sources, Seq<int> Cutters)> Pieces, Seq<(Seq<int> Sources, Error Error)> Faults) Read(object report, Seq<int> sources) {
        Seq<(Seq<int> Sources, Error Error)> unnamed = Succeeded(report) ? [] : [([], Fault.Of(RhinoReason.Declined, Seq<Finding>()))];
        return (
            RaisedTolerance(report),
            toSeq((object[])Results(report)).Choose(row => Optional(Piece(row)).Map(brep => (
                Brep: brep,
                Sources: FirstSetIndices(row) switch { [] => sources, var indices => toSeq(indices).Map(index => sources[index]).Strict() },
                Cutters: toSeq(SecondSetIndices(row)).Strict()))).Strict(),
            toSeq((object[])Failures(report)).Map<(Seq<int> Sources, Error Error)>(row => (
                toSeq(FirstSetIndices(row)).Map(index => sources[index]).Strict(),
                Fault.Of(RhinoReason.Declined, Finding.Locations(
                    (DefectKind.NakedEdges, Conversions.Rows(NakedEdgePoints(row))),
                    (DefectKind.BadIntersections, Conversions.Rows(BadIntersectionPoints(row))),
                    (DefectKind.NonManifoldEdges, Conversions.Rows(NonManifoldEdgePoints(row))))))).Strict() + unnamed);
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Succeeded")]
    private static extern bool Succeeded([UnsafeAccessorType(Report)] object report);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_RaisedTolerance")]
    private static extern bool RaisedTolerance([UnsafeAccessorType(Report)] object report);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Results")]
    [return: UnsafeAccessorType(Rows)]
    private static extern object Results([UnsafeAccessorType(Report)] object report);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Failures")]
    [return: UnsafeAccessorType(Rows)]
    private static extern object Failures([UnsafeAccessorType(Report)] object report);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Brep")]
    private static extern Brep? Piece([UnsafeAccessorType(Row)] object row);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_FirstSetIndices")]
    private static extern int[] FirstSetIndices([UnsafeAccessorType(Row)] object row);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_SecondSetIndices")]
    private static extern int[] SecondSetIndices([UnsafeAccessorType(Row)] object row);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_NakedEdgePoints")]
    private static extern Point3d[] NakedEdgePoints([UnsafeAccessorType(Row)] object row);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_BadIntersectionPoints")]
    private static extern Point3d[] BadIntersectionPoints([UnsafeAccessorType(Row)] object row);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_NonManifoldEdgePoints")]
    private static extern Point3d[] NonManifoldEdgePoints([UnsafeAccessorType(Row)] object row);
}
