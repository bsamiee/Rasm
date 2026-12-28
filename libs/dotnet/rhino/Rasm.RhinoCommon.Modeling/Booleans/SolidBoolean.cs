using System.Collections.Generic;
using System.Runtime.CompilerServices;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();
}

public sealed record SolidPiece(Brep Brep, Seq<int> Sources, Seq<int> Cutters);

internal sealed record SolidContent(uint Remainder, int Faces, int Edges);

internal sealed record SolidGroup(Seq<int> Inputs, Seq<int> Cutters, (Tolerances Tolerances, Seq<SolidContent> Inputs, Seq<SolidContent> Cutters) Content) {
    internal Seq<SolidPiece> Pieces { get; init; }

    internal Seq<(int Source, Error Error)> Refused { get; init; }

    internal bool Raised { get; init; }
}

public sealed record SolidBooleanShapes : Shapes<Brep> {
    private readonly SolidBoolean _operation;

    public Seq<SolidPiece> Pieces { get; }

    internal Seq<SolidGroup> Groups { get; }

    internal SolidBooleanShapes(SolidBoolean operation, Seq<SolidGroup> groups)
        : base(groups.Bind(static group => group.Pieces.Map(static piece => piece.Brep)).Strict()) {
        (_operation, Groups) = (operation, groups);
        Pieces = groups.Bind(static group => group.Pieces.Map(piece =>
            piece with { Sources = Numbered(group.Inputs, piece.Sources), Cutters = Numbered(group.Cutters, piece.Cutters) })).Strict();
        Refused = groups.Bind(static group => group.Refused.Map(row => (Seq(group.Inputs[row.Source]), Numbered(group.Cutters, row.Error)))).Strict();
        Sources = Pieces.Map(static piece => piece.Sources).Strict();
        Seq<int> raised = groups.Filter(static group => group.Raised).Bind(static group => group.Inputs).Strict();
        Seq<int> unused = toSeq(groups.Bind(static group => group.Inputs).Except(Sources.Flatten()).Except(Refused.Bind(static row => row.At))).Strict();
        Findings = [
            .. operation.LooserTolerance.Filter(_ => !raised.IsEmpty).Map<Finding>(tolerance => new Finding.ToleranceRaised(tolerance, raised)).ToSeq(),
            .. Conversions.Present<Finding>(!unused.IsEmpty, new Finding.Unused(unused)).ToSeq(),
        ];
    }

    private static Seq<int> Numbered(Seq<int> places, Seq<int> at) => at.Map(index => places[index]).Strict();

    private static Error Numbered(Seq<int> cutters, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Subject: Seq<Finding> findings } fault
            ? fault with { Subject = findings.Map(finding => finding is Finding.FailedCutters failed ? new Finding.FailedCutters(Numbered(cutters, failed.Inputs)) : finding).Strict() }
            : leaf)).As());

    public Seq<Brep> From(int input) => Pieces.Filter(piece => piece.Sources.Exists(input.Equals)).Map(static piece => piece.Brep).Strict();

    // --- [REVISIONS]

    public IO<SolidBooleanShapes> Updated(Conditions conditions, Operands<Brep> operands) => _operation.Revised(conditions, operands, Some(this), attempt: false);

    public IO<SolidBooleanShapes> AttemptUpdated(Conditions conditions, Operands<Brep> operands) => _operation.Revised(conditions, operands, Some(this), attempt: true);

    internal Fin<Unit> Released(SolidBooleanShapes into)
        => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated)))
            .Map(owned => Calls.Disposed(toSeq(owned.AsEnumerable().Except<IDisposable>(into.Values.AsEnumerable(), ReferenceEqualityComparer.Instance))));
}

public sealed record SolidBoolean(SetOperation Operation) : IOperation<Operands<Brep>, SolidBooleanShapes> {
    public bool ManifoldOnly { get; init; } = true;

    public bool Prepare { get; init; }

    public Option<double> LooserTolerance { get; init; }

    public Option<Plane> Planar { get; init; }

    public IO<SolidBooleanShapes> Run(Conditions conditions, Operands<Brep> operands) => Revised(conditions, operands, None, attempt: false);

    public IO<SolidBooleanShapes> Attempt(Conditions conditions, Operands<Brep> operands) => Revised(conditions, operands, None, attempt: true);

    internal IO<SolidBooleanShapes> Revised(Conditions conditions, Operands<Brep> operands, Option<SolidBooleanShapes> prior, bool attempt)
        => (from supported in IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            from looser in IO.lift(Fault.Unless(LooserTolerance.ForAll(value => value > conditions.Tolerances.Absolute && value < double.PositiveInfinity),
                RhinoReason.OutOfRange, (conditions.Tolerances.Absolute, LooserTolerance)))
            let inputs = Operation == SetOperation.Union ? operands.All.Count : operands.First.Count
            from groups in Grouped(conditions.Tolerances, operands.All, inputs)
            let held = prior.Map(static made => made.Groups).IfNone([])
            let standing = Shapes.Matched(held.Map(static solid => solid.Content).Strict(), groups.Map(static solid => solid.Content).Strict())
            from fresh in Scopes.Acquired(Made(conditions, operands.All, inputs, groups.Zip(standing).Filter(static row => row.Second.IsNone).Map(static row => row.First).Strict()))
            let made = fresh.Groups.ToFrozenDictionary(static solid => solid.Inputs[0])
            let whole = new SolidBooleanShapes(this, groups.Zip(standing).Map(row => row.Second.Match(
                Some: at => held[at] with { Inputs = row.First.Inputs, Cutters = row.First.Cutters },
                None: () => made[row.First.Inputs[0]])).Strict())
            from complete in IO.lift(attempt ? unit : whole.Complete)
            from replaced in IO.lift(() => prior.Match(Some: old => old.Released(whole), None: static () => Fin.Succ(unit)).Bind(_ => fresh.Released(whole)))
            select whole).BracketFail();

    // --- [GROUPS]

    private IO<Seq<SolidGroup>> Grouped(Tolerances tolerances, Seq<Brep> breps, int inputs)
        => from read in Calls.OnGeometry([.. breps], IO.lift(() => breps.Map(static brep =>
               (Content: new SolidContent(brep.DataCRC(0u), brep.Faces.Count, brep.Edges.Count), Box: brep.GetBoundingBox(accurate: false))).Strict()))
           let everywhere = read.Map(static row => row.Box).Filter(static box => box.IsValid)
               .Fold(new BoundingBox(Point3d.Origin, Point3d.Origin), static (held, box) => BoundingBox.Union(held, box))
           let boxes = read.Map(row => row.Box.IsValid ? row.Box : everywhere).Strict()
           let contents = read.Map(static row => row.Content).Strict()
           from pairs in SpatialSearch.Overlaps(boxes.Take(inputs).Strict(), LooserTolerance.IfNone(tolerances.Absolute),
               Conversions.Present(Operation != SetOperation.Union, boxes.Skip(inputs).Strict()))
           select (Operation == SetOperation.Union ? Connected(inputs, pairs) : Reaching(inputs, pairs)).Map(solid => new SolidGroup(solid.Inputs, solid.Cutters, (tolerances,
               solid.Inputs.Map(at => contents[at]).Strict(), solid.Cutters.Map(at => contents[inputs + at]).Strict()))).Strict();

    private static Seq<(Seq<int> Inputs, Seq<int> Cutters)> Connected(int inputs, Seq<(int First, int Second)> pairs) {
        ForestDisjointSet<int> parts = TopologyGraph.Partition(Enumerable.Range(0, inputs), pairs);
        return toSeq(Enumerable.Range(0, inputs).GroupBy(parts.FindSet)).Map(static part => (toSeq(part).Strict(), Seq<int>())).Strict();
    }

    private static Seq<(Seq<int> Inputs, Seq<int> Cutters)> Reaching(int inputs, Seq<(int First, int Second)> pairs) {
        ILookup<int, int> near = pairs.ToLookup(static pair => pair.First, static pair => pair.Second);
        return toSeq(Range(0, inputs)).Map(input => (Seq(input), toSeq(near[input].Order()).Strict())).Strict();
    }

    private IO<SolidBooleanShapes> Made(Conditions conditions, Seq<Brep> breps, int inputs, Seq<SolidGroup> groups) {
        Seq<int> needed = toSeq(groups.Bind(group => group.Inputs + group.Cutters.Map(at => inputs + at)).Distinct().Order()).Strict();
        return groups.IsEmpty ? IO.pure(new SolidBooleanShapes(this, [])) : Operations.Abandonable(needed.Map(at => breps[at]).Strict(), held => (
            from ready in needed.Zip(held).MapM(row => Ready(conditions, row.Second).Try().runFin.As().Map(brep => (At: row.First, Brep: brep)))
            let usable = ready.ToFrozenDictionary(static row => row.At, static row => row.Brep)
            from rows in groups.Map(static (solid, at) => (Source: at, Item: solid)).Apart(conditions, solid => Scopes.Captured(
                Combined(conditions.Tolerances.Absolute, solid, solid.Inputs.Map(at => usable[at]).Strict(), solid.Cutters.Map(at => usable[inputs + at]).Strict()),
                static made => made.Pieces.Map(static piece => piece.Brep).AsEnumerable())).BracketFail()
            let refused = rows.Refused.Map(row => groups[row.At[0]] with { Refused = groups[row.At[0]].Inputs.Map((_, at) => (at, row.Error)).Strict() })
            select new SolidBooleanShapes(this, rows.Made.Map(static row => row.Made).Strict() + refused.Strict())).Bracket());
    }

    private IO<Brep> Ready(Conditions conditions, Brep brep)
        => from valid in IO.lift(() => Calls.Validated<Brep>(brep, nameof(SolidBoolean)))
           from manifold in IO.lift(() => !ManifoldOnly || valid.IsManifold
               ? Fin.Succ(unit)
               : Fault.Of(RhinoReason.Mismatched, Diagnosis.Located(conditions.Tolerances.Absolute, [valid], DefectKind.NonManifoldEdges)))
           from ready in Prepare ? Scopes.Acquired(BrepEdit.PrepareForBooleans.Run<Brep>(conditions, valid)) : IO.pure(valid)
           select ready;

    private IO<SolidGroup> Combined(double tolerance, SolidGroup part, Seq<Fin<Brep>> inputs, Seq<Fin<Brep>> cutters) {
        return Operation.Map(
            union: United(tolerance, part, inputs),
            intersection: Parted(Inside),
            difference: Parted(Outside),
            split: Parted((solid, tools, asked) => Scopes.Transfer(Seq(Outside(solid, tools, asked), Inside(solid, tools, asked))).Map(static halves => halves.Flatten().Strict())));

        IO<SolidGroup> Parted(Func<Brep, Seq<(int At, Brep Brep)>, double, IO<Seq<Brep>>> cut)
            => (from solid in IO.lift(inputs[0])
                from tools in IO.lift(Calls.Each(cutters, static (cutter, at) => cutter.Map(brep => (At: at, Brep: brep)).MapFail(error => Against(at, error))))
                from exact in cut(solid, tools, tolerance).Map(static made => (Pieces: made, Raised: false))
                    | @catch(static error => !error.WasCancelled, error => LooserTolerance.Match(
                        Some: looser => cut(solid, tools, looser).Map(static made => (Pieces: made, Raised: true))
                            | @catch(static again => !again.WasCancelled, _ => IO.fail<(Seq<Brep> Pieces, bool Raised)>(error)),
                        None: () => IO.fail<(Seq<Brep> Pieces, bool Raised)>(error)))
                from owned in Scopes.Acquired(IO.pure(exact.Pieces))
                from pieces in IO.lift(() => owned.Map(piece => new SolidPiece(piece, [0],
                    Reached(exact.Raised ? LooserTolerance.IfNone(tolerance) : tolerance, solid, piece, tools))).Strict())
                select part with { Pieces = pieces, Raised = exact.Raised }).BracketFail();
    }

    private static Error Against(int cutter, Error error)
        => Fault.Contextualize(error, error.Reasons<RhinoReason>().Head.IfNone(RhinoReason.Declined), Seq<Finding>(new Finding.FailedCutters([cutter])));

    private IO<Seq<Brep>> Closed(Brep solid, double tolerance, IO<Seq<Brep>> cut)
        => (from pieces in Scopes.Acquired(cut)
            from closed in IO.lift(() => Calls.Each(pieces, (piece, _) => Closed(solid.IsSolid, tolerance, piece)))
            select pieces).BracketFail();

    private Fin<Brep> Closed(bool closed, double tolerance, Brep piece)
        => Calls.Validated<Brep>(piece, nameof(SolidBoolean)).Bind(valid => !closed || !ManifoldOnly || valid.IsSolid
            ? Fin.Succ(valid)
            : Fault.Of(RhinoReason.Declined, Diagnosis.Located(tolerance, [valid], DefectKind.NakedEdges)));

    // --- [UNIONS]

    private IO<SolidGroup> United(double tolerance, SolidGroup part, Seq<Fin<Brep>> inputs) {
        Seq<(int At, Brep Brep)> usable = inputs.Choose(static (at, input) => input.ToOption().Map(brep => (At: at, Brep: brep))).Strict();
        Seq<(int Source, Error Error)> unusable = inputs.Choose(static (at, input) => input.Match(
            Succ: static _ => Option<(int Source, Error Error)>.None, Fail: error => Some((Source: at, Error: error)))).Strict();
        return (from exact in Scopes.Captured(Merged(tolerance, usable), static made => made.Pieces.Map(static piece => piece.Brep).AsEnumerable())
                from again in LooserTolerance.Filter(_ => !exact.Refused.IsEmpty)
                    .Traverse(looser => Scopes.Captured(Merged(looser, usable), static made => made.Pieces.Map(static piece => piece.Brep).AsEnumerable())).As()
                let better = again.Filter(static made => made.Refused.IsEmpty)
                let kept = better.IfNone(exact)
                from dropped in IO.lift(() => Calls.Disposed((better.IsSome ? exact.Pieces : again.ToSeq().Bind(static made => made.Pieces)).Map(static piece => piece.Brep).Strict()))
                select part with { Pieces = kept.Pieces, Raised = better.IsSome, Refused = toSeq((unusable + kept.Refused).OrderBy(static row => row.Source)).Strict() }).BracketFail();
    }

    private IO<(Seq<SolidPiece> Pieces, Seq<(int Source, Error Error)> Refused)> Merged(double tolerance, Seq<(int At, Brep Brep)> rows)
        => (rows, Planar.ToSeq()) switch {
            ([], _) => IO.pure((Pieces: Seq<SolidPiece>(), Refused: Seq<(int Source, Error Error)>())),
            (_, [var plane, ..]) => (
                from made in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(rows.Map(static row => row.Brep), plane, tolerance)))
                from covered in IO.lift(() => Covered(tolerance, rows, made))
                select (Pieces: covered, Refused: Seq<(int Source, Error Error)>())).BracketFail(),
            ([var only], _) => BrepCut.Shells(only.Brep)
                .Map(parts => (Pieces: parts.Values.Map(piece => new SolidPiece(piece, [only.At], [])).Strict(), Refused: Seq<(int Source, Error Error)>())),
            _ => (
                from answer in BrepBooleans.Union(rows, tolerance, ManifoldOnly)
                from faults in IO.lift(() => answer.Faults + answer.Pieces.Choose(row => Closed(
                        rows.Filter(input => row.Sources.Exists(input.At.Equals)).ForAll(static input => input.Brep.IsSolid), tolerance, row.Brep)
                    .Match(Succ: static _ => Option<(Seq<int> Sources, Error Error)>.None, Fail: error => Some((row.Sources, Error: error)))).Strict())
                let blamed = toHashSet(faults.Bind(static fault => fault.Sources))
                let sorted = answer.Pieces.Partition(row => row.Sources.ForAll(blamed.Contains))
                from dropped in IO.lift(() => Calls.Disposed(sorted.First.Map(static row => row.Brep).Strict()))
                let kept = sorted.Second.Map(static row => new SolidPiece(row.Brep, row.Sources, [])).Strict()
                let settled = toHashSet(kept.Bind(static piece => piece.Sources))
                select (Pieces: kept, Refused: rows.Map(static row => row.At).Filter(at => !settled.Contains(at)).Choose(at => Told(faults, at)).Strict())).BracketFail(),
        };

    private static Option<(int Source, Error Error)> Told(Seq<(Seq<int> Sources, Error Error)> faults, int source) {
        Seq<(Seq<int> Sources, Error Error)> named = faults.Filter(fault => fault.Sources.Exists(source.Equals)).Strict();
        Seq<Error> told = (named.IsEmpty ? faults.Filter(static fault => fault.Sources.IsEmpty) : named).Map(static fault => fault.Error).Strict();
        return Conversions.Present(!told.IsEmpty, (Source: source, Error: Error.Many(told)));
    }

    private static Fin<Seq<SolidPiece>> Covered(double tolerance, Seq<(int At, Brep Brep)> rows, Seq<Brep> regions)
        => from owners in Calls.Each(rows, (row, _) => Calls.Each(toSeq(row.Brep.Faces), (face, _) =>
               face.InteriorPoint().Bind(point => regions.Map(static (region, index) => (Region: region, Index: index)).Find(held => Touches(tolerance, held.Region, point))
                   .Map(held => (Region: held.Index, row.At))
                   .ToFin(Fault.Of(RhinoReason.Missing, point, row.At)))))
           let byRegion = owners.Flatten().Distinct().ToLookup(static entry => entry.Region, static entry => entry.At)
           select regions.Map((region, index) => new SolidPiece(region, toSeq(byRegion[index]).Strict(), [])).Strict();

    // --- [CUTS]

    private IO<Seq<Brep>> Outside(Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance) {
        return (cutters, Planar.ToSeq()) switch {
            ([], _) => Calls.Copied(solid).Map(static copy => Seq(copy)),
            (_, [var plane, ..]) => InTurn((piece, cutter) => Calls.Many(() => Brep.CreatePlanarDifference(piece, cutter.Brep, plane, tolerance), minimum: 0)),
            ([_], _) => Together(solid, cutters),
            _ => Together(solid, cutters) | @catch(static error => !error.WasCancelled, _ => InTurn((piece, cutter) => Together(piece, [cutter]))),
        };

        IO<Seq<Brep>> Together(Brep piece, Seq<(int At, Brep Brep)> tools) => Closed(piece, tolerance, BrepBooleans.Difference(piece, tools, tolerance, ManifoldOnly));

        IO<Seq<Brep>> InTurn(Func<Brep, (int At, Brep Brep), IO<Seq<Brep>>> cut)
            => Shapes.Successive(Seq(solid), cutters, (pieces, cutter) => Scopes.Transfer(pieces.Map(piece => cut(piece, cutter))).Map(static cuts => cuts.Flatten().Strict()),
                static prior => prior.AsEnumerable());
    }

    private IO<Seq<Brep>> Inside(Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance)
        => (cutters, Planar.ToSeq()) switch {
            ([], _) => IO.pure(Seq<Brep>()),
            (_, [var plane, ..]) => (
                from regions in cutters is [var only]
                    ? IO.pure(Seq(only.Brep))
                    : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(cutters.Map(static cutter => cutter.Brep), plane, tolerance)))
                from pieces in Scopes.Transfer(regions.Map(region => Calls.Many(() => Brep.CreatePlanarIntersection(solid, region, plane, tolerance), minimum: 0)))
                select pieces.Flatten().Strict()).Bracket(),
            _ => Closed(solid, tolerance, BrepBooleans.Intersection(solid, cutters, tolerance, ManifoldOnly)),
        };

    private Seq<int> Reached(double tolerance, Brep solid, Brep piece, Seq<(int At, Brep Brep)> cutters) {
        bool On(Brep brep, Point3d point) => Planar.IsSome ? brep.Edges.Any(edge => edge.ClosestPoint(point, out double _, tolerance)) : Touches(tolerance, brep, point);
        Seq<Point3d> points = (cutters.IsEmpty, Planar.IsSome) switch {
            (true, _) => [],
            (_, true) => toSeq(piece.Edges).Map(static edge => edge.PointAt(edge.Domain.Mid)),
            (_, false) => toSeq(piece.Faces).Choose(static face => face.InteriorPoint().ToOption()),
        };
        return toSeq(points.Bind(point => cutters.Filter(cutter => On(cutter.Brep, point)).Strict() is { IsEmpty: false } found && !On(solid, point) ? found.Map(static cutter => cutter.At) : [])
            .Distinct().Order()).Strict();
    }

    private static bool Touches(double tolerance, Brep brep, Point3d point)
        => brep.ClosestPoint(point, out Point3d _, out ComponentIndex _, out double _, out double _, tolerance, out Vector3d _);
}

file sealed record BooleanAnswer(Seq<(Brep Brep, Seq<int> Sources)> Pieces, Seq<(Seq<int> Sources, Error Error)> Faults);

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class BrepBooleans {
    private const string Owner = "Rhino.Geometry.BrepBoolean, RhinoCommon";
    private const string Report = "Rhino.Geometry.BrepBooleanResults, RhinoCommon";
    private const string Row = "Rhino.Geometry.BrepBooleanResult, RhinoCommon";
    private const string Rows = "Rhino.Geometry.BrepBooleanResult[], RhinoCommon";

    // --- [CALLS]

    internal static IO<BooleanAnswer> Union(Seq<(int At, Brep Brep)> inputs, double tolerance, bool manifoldOnly) {
        Seq<Brep> breps = inputs.Map(static input => input.Brep).Strict();
        return Answered(inputs, [], () => Union(owner: null, breps, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false), () => {
            Brep[]? made = Brep.CreateBooleanUnionWithIndexMap(breps, tolerance, manifoldOnly, out int[][]? map);
            return made?.Zip(map ?? [], static (piece, owners) => (piece, owners));
        });
    }

    internal static IO<Seq<Brep>> Difference(Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance, bool manifoldOnly) {
        Seq<Brep> tools = cutters.Map(static cutter => cutter.Brep).Strict();
        return Cut(solid, cutters, () => Difference(owner: null, [solid], tools, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false),
            () => Brep.CreateBooleanDifferenceWithIndexMap([solid], tools, tolerance, manifoldOnly, out int[] _));
    }

    internal static IO<Seq<Brep>> Intersection(Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance, bool manifoldOnly) {
        Seq<Brep> tools = cutters.Map(static cutter => cutter.Brep).Strict();
        return Cut(solid, cutters, () => Intersection(owner: null, [solid], tools, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false), () => {
            Brep[]? made = Brep.CreateBooleanIntersection([solid], tools, tolerance, manifoldOnly);
            bool exact = made is null || Diagnosis.Located(tolerance, toSeq(made), DefectKind.LooseEdges).IsEmpty;
            return exact ? made : Calls.Disposed(toSeq(made)).Return(default(Brep[]));
        });
    }

    private static IO<Seq<Brep>> Cut(Brep solid, Seq<(int At, Brep Brep)> cutters, Func<object> reported, Func<Brep[]?> plain)
        => (from answer in Answered([(0, solid)], cutters, reported, () => plain()?.Select(static piece => (piece, System.Array.Empty<int>())))
            from accepted in IO.lift(answer.Faults.IsEmpty ? Fin.Succ(unit) : Error.Many(answer.Faults.Map(static fault => fault.Error)))
            select answer.Pieces.Map(static row => row.Brep).Strict()).BracketFail();

    private static IO<BooleanAnswer> Answered(
        Seq<(int At, Brep Brep)> inputs, Seq<(int At, Brep Brep)> cutters, Func<object> reported, Func<IEnumerable<(Brep Piece, int[] Sources)>?> plain) {
        return Captured(() => Read(reported()))
            | @catch(static error => error.HasException<MissingMemberException>() || error.HasException<TypeLoadException>(), _ => Captured(() => plain() is { } made
                ? new BooleanAnswer(toSeq(made).Map(row => (row.Piece, From(row.Sources))).Strict(), [])
                : new BooleanAnswer([], [([], Declined([], []))])));

        static IO<BooleanAnswer> Captured(Func<BooleanAnswer> answer) => Scopes.Captured(answer, static made => made.Pieces.Map(static row => row.Brep).AsEnumerable());

        BooleanAnswer Read(object report) {
            Seq<(Seq<int> Sources, Error Error)> named = toSeq((object[])Failures(report)).Map<(Seq<int> Sources, Error Error)>(row => (
                toSeq(FirstSetIndices(row)).Map(index => inputs[index].At).Strict(),
                Declined(SecondSetIndices(row), Finding.Locations(
                    (DefectKind.NakedEdges, Conversions.Rows(NakedEdgePoints(row))),
                    (DefectKind.BadIntersections, Conversions.Rows(BadIntersectionPoints(row))),
                    (DefectKind.NonManifoldEdges, Conversions.Rows(NonManifoldEdgePoints(row))))))).Strict();
            return new(
                toSeq((object[])Results(report)).Choose(row => Optional(Piece(row)).Map(brep => (brep, From(FirstSetIndices(row))))).Strict(),
                named.IsEmpty && !Succeeded(report) ? [([], Declined([], []))] : named);
        }

        Seq<int> From(int[] at) => (at is [] ? inputs : toSeq(at).Map(index => inputs[index])).Map(static input => input.At).Strict();

        Error Declined(int[] at, Seq<Finding> places) => Fault.Of(RhinoReason.Declined, places + (cutters, at) switch {
            ([var only], _) => [new Finding.FailedCutters([only.At])],
            (_, []) => Seq<Finding>(),
            _ => [new Finding.FailedCutters(toSeq(at).Map(index => cutters[index].At).Strict())],
        });
    }

    // --- [REPORT]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    private static extern object Union(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> breps, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    private static extern object Intersection(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> firstSet, IEnumerable<Brep> secondSet, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType(Report)]
    private static extern object Difference(
        [UnsafeAccessorType(Owner)] object? owner, IEnumerable<Brep> firstSet, IEnumerable<Brep> secondSet, double tolerance, bool manifoldOnly, bool stopOnFirstError, bool tryLooserTolerance);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_Succeeded")]
    private static extern bool Succeeded([UnsafeAccessorType(Report)] object report);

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
