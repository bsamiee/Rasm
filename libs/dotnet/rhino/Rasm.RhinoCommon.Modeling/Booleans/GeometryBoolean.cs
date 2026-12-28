using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using QuikGraph.Collections;
using Rasm.ClangSharp;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Commands;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();
}

internal sealed record SolidContent(uint Remainder, int Faces, int Edges);

internal sealed record SolidGroup(Seq<int> Inputs, Seq<int> Cutters, (Tolerances Tolerances, Seq<SolidContent> Inputs, Seq<SolidContent> Cutters) Content) {
    internal Seq<(Brep Brep, Seq<int> Sources, Seq<int> Cutters)> Pieces { get; init; }

    internal Seq<(int Source, Error Error)> Refused { get; init; }

    internal bool Raised { get; init; }
}

public sealed record BooleanShapes<T> : Shapes<T> where T : GeometryBase {
    private readonly Option<GeometryBoolean> _operation;

    private readonly Seq<Seq<int>> _cutters;
    internal Seq<SolidGroup> Groups { get; init; }

    [Description("What made each piece. Only a solid operation can attribute the cutters at the boundary")]
    public Seq<(T Piece, Seq<int> Sources, Seq<int> Cutters)> Pieces
        => Values.Map((piece, index) => (Piece: piece, Sources: Sources.At(index).IfNone([]), Cutters: _cutters.At(index).IfNone([])));

    internal BooleanShapes(Seq<T> values, Seq<Seq<int>> sources) : base(values) => Sources = sources;

    internal BooleanShapes(GeometryBoolean operation, Seq<SolidGroup> groups, Seq<T> values) : base(values) {
        _operation = Some(operation);
        Groups = groups;
        Sources = groups.Bind(static group => group.Pieces.Map(piece => Numbered(group.Inputs, piece.Sources))).Strict();
        _cutters = groups.Bind(static group => group.Pieces.Map(piece => Numbered(group.Cutters, piece.Cutters))).Strict();
        Refused = groups.Bind(static group => group.Refused.Map(row => (Seq(group.Inputs[row.Source]), Numbered(group.Cutters, row.Error)))).Strict();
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

    public Seq<T> From(int input) => Values.Zip(Sources).Filter(row => row.Second.Exists(input.Equals)).Map(static row => row.First).Strict();

    [Description("Recomputes only changed solids and takes over the standing pieces once every group succeeds")]
    public IO<BooleanShapes<T>> Updated(Conditions conditions, Operands operands) => Revised(conditions, operands, attempt: false);

    public IO<BooleanShapes<T>> AttemptUpdated(Conditions conditions, Operands operands) => Revised(conditions, operands, attempt: true);

    private IO<BooleanShapes<T>> Revised(Conditions conditions, Operands operands, bool attempt)
        => _operation.Match(Some: operation => operation.Combined(conditions, operands, Some(this), attempt),
            None: static () => IO.fail<BooleanShapes<T>>(Fault.Of(RhinoReason.Unsupported, nameof(Updated))));

    internal Fin<Unit> Released(IEnumerable<IDisposable> kept)
        => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated)))
            .Map(owned => Calls.Disposed(toSeq(owned.AsEnumerable().Except<IDisposable>(kept, ReferenceEqualityComparer.Instance))));
}

[Description("Combines planar curves, solids or meshes. Run requires every input to succeed. Attempt keeps the pieces and names each refusal")]
public sealed record GeometryBoolean(SetOperation Operation) : IOperation<Operands, BooleanShapes<GeometryBase>> {
    public bool ManifoldOnly { get; init; } = true;
    public bool Prepare { get; init; }
    public Option<double> LooserTolerance { get; init; }
    public Option<Plane> Planar { get; init; }
    public MeshCutting Cutting { get; init; } = new();
    public bool ResolveSelfIntersections { get; init; }
    public Option<double> OverlapTolerance { get; init; }

    public IO<BooleanShapes<GeometryBase>> Run(Conditions conditions, Operands operands) => Run<GeometryBase>(conditions, operands);

    public IO<BooleanShapes<GeometryBase>> Attempt(Conditions conditions, Operands operands) => Attempt<GeometryBase>(conditions, operands);

    public IO<BooleanShapes<T>> Run<T>(Conditions conditions, Operands operands) where T : GeometryBase => Combined<T>(conditions, operands, None, attempt: false);

    public IO<BooleanShapes<T>> Attempt<T>(Conditions conditions, Operands operands) where T : GeometryBase => Combined<T>(conditions, operands, None, attempt: true);

    internal IO<BooleanShapes<T>> Combined<T>(Conditions conditions, Operands operands, Option<BooleanShapes<T>> prior, bool attempt) where T : GeometryBase {
        return (from first in Operand.Resolved(operands.First)
                from second in Operand.Resolved(operands.Second)
                let all = (first + second).Strict()
                let work = first.IsEmpty ? second : first
                from result in work switch {
                    _ when !work.IsEmpty && work.ForAll(static shape => shape is Curve) =>
                        With(Calls.OnGeometry(all, IO.lift(() => Shapes<Curve>.Typed(all)).Bind(curves =>
                            OnCurves(conditions.Tolerances.Absolute, curves.Take(first.Count), curves.Skip(first.Count)))), mesh: false),
                    _ when !work.IsEmpty && work.ForAll(static shape => shape is Mesh) =>
                        With(all.MapM(shape => Crossing.Meshed(conditions, shape)).Bind(meshes => Operations.Detached(meshes,
                            held => OnMeshes(conditions, held.Take(first.Count).Strict(), held.Skip(first.Count).Strict()))), mesh: true),
                    _ when all.Exists(static shape => shape is Curve) => IO.fail<BooleanShapes<T>>(Fault.Of(RhinoReason.Mismatched, operands)),
                    _ when Unsupported(solids: true, meshes: false).ToSeq() is [var setting] => IO.fail<BooleanShapes<T>>(Fault.Of(RhinoReason.Unsupported, setting)),
                    _ => all.MapM(BrepConversion.Scoped).Bind(breps => Revised(conditions, breps, Operation == SetOperation.Union ? breps.Count : first.Count, prior, attempt)),
                }
                select result).Bracket();

        Option<string> Unsupported(bool solids, bool meshes)
            => Seq<(bool Set, string Name)>(
                (!solids && prior.IsSome, nameof(BooleanShapes<T>.Updated)),
                (!solids && !ManifoldOnly, nameof(ManifoldOnly)),
                (!solids && Prepare, nameof(Prepare)),
                (!solids && Planar.IsSome, nameof(Planar)),
                (!solids && LooserTolerance.IsSome, nameof(LooserTolerance)),
                (!meshes && !Cutting.Unchanged, nameof(Cutting)),
                (!meshes && ResolveSelfIntersections, nameof(ResolveSelfIntersections)),
                (!meshes && OverlapTolerance.IsSome, nameof(OverlapTolerance)))
                .Find(static row => row.Set).Map(static row => row.Name);

        IO<BooleanShapes<T>> With<TPiece>(IO<Shapes<TPiece>> pieces, bool mesh) where TPiece : GeometryBase
            => Unsupported(solids: false, meshes: mesh).Match(
                Some: static setting => IO.fail<BooleanShapes<T>>(Fault.Of(RhinoReason.Unsupported, setting)),
                None: () => Scopes.Transfer(pieces, made => IO.lift(
                    from complete in (attempt ? Fin.Succ(unit) : made.Complete)
                    from values in Shapes<T>.Typed([.. made.Values])
                    select new BooleanShapes<T>(values, made.Sources) { Refused = made.Refused, Findings = made.Findings })));
    }

    // --- [SOLIDS]

    private IO<BooleanShapes<T>> Revised<T>(Conditions conditions, Seq<Brep> breps, int inputs, Option<BooleanShapes<T>> prior, bool attempt) where T : GeometryBase
        => (from supported in IO.lift(Fault.Unless(Planar.IsNone || ManifoldOnly, RhinoReason.Unsupported, (Planar, ManifoldOnly)))
            from looser in IO.lift(Fault.Unless(LooserTolerance.ForAll(value => value > conditions.Tolerances.Absolute && value < double.PositiveInfinity),
                RhinoReason.OutOfRange, (conditions.Tolerances.Absolute, LooserTolerance)))
            from groups in Grouped(conditions.Tolerances, breps, inputs)
            let held = prior.Map(static made => made.Groups).IfNone([])
            let standing = Shapes.Matched(held.Map(static solid => solid.Content).Strict(), groups.Map(static solid => solid.Content).Strict())
            from fresh in Scopes.Acquired(Made(conditions, breps, inputs, groups.Zip(standing).Filter(static row => row.Second.IsNone).Map(static row => row.First).Strict()))
            let made = fresh.Groups.ToFrozenDictionary(static solid => solid.Inputs[0])
            let ordered = groups.Zip(standing).Map(row => row.Second.Match(
                Some: at => held[at] with { Inputs = row.First.Inputs, Cutters = row.First.Cutters },
                None: () => made[row.First.Inputs[0]])).Strict()
            from values in IO.lift(Shapes<T>.Typed([.. ordered.Bind(static solid => solid.Pieces.Map(static piece => piece.Brep))]))
            let whole = new BooleanShapes<T>(this, ordered, values)
            from complete in IO.lift(attempt ? Fin.Succ(unit) : whole.Complete)
            from replaced in IO.lift(() => prior.Match(Some: old => old.Released(values.AsEnumerable()), None: static () => Fin.Succ(unit))
                .Bind(_ => fresh.Released(values.AsEnumerable())))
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

    private IO<BooleanShapes<Brep>> Made(Conditions conditions, Seq<Brep> breps, int inputs, Seq<SolidGroup> groups) {
        Seq<int> needed = toSeq(groups.Bind(group => group.Inputs + group.Cutters.Map(at => inputs + at)).Distinct().Order()).Strict();
        return groups.IsEmpty ? IO.lift(static () => Fresh([])) : Operations.Abandonable(needed.Map(at => breps[at]).Strict(), held => (
            from ready in needed.Zip(held).MapM(row => Ready(conditions, row.Second).Try().runFin.As().Map(brep => (At: row.First, Brep: brep)))
            let usable = ready.ToFrozenDictionary(static row => row.At, static row => row.Brep)
            from rows in groups.Map(static (solid, at) => (Source: at, Item: solid)).Apart(conditions, solid => Scopes.Captured(
                Combined(conditions.Tolerances.Absolute, solid, solid.Inputs.Map(at => usable[at]).Strict(), solid.Cutters.Map(at => usable[inputs + at]).Strict()),
                static made => made.Pieces.Map(static piece => piece.Brep).AsEnumerable())).BracketFail()
            let refused = rows.Refused.Map(row => groups[row.At[0]] with { Refused = groups[row.At[0]].Inputs.Map((_, at) => (at, row.Error)).Strict() })
            select Fresh(rows.Made.Map(static row => row.Made).Strict() + refused.Strict())).Bracket());

        static BooleanShapes<Brep> Fresh(Seq<SolidGroup> parts)
            => new(parts.Bind(static group => group.Pieces.Map(static piece => piece.Brep)).Strict(), []) { Groups = parts };
    }

    private IO<Brep> Ready(Conditions conditions, Brep brep)
        => from valid in IO.lift(() => Calls.Validated<Brep>(brep, nameof(GeometryBoolean)))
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
                from tools in IO.lift(Calls.Each(cutters, static (cutter, at) => cutter.Map(brep => (At: at, Brep: brep)).MapFail(error =>
                    Fault.Contextualize(error, error.Reasons<RhinoReason>().Head.IfNone(RhinoReason.Declined), Seq<Finding>(new Finding.FailedCutters([at]))))))
                from exact in Scopes.Acquired(cut(solid, tools, tolerance)).Map(static made => (Pieces: made, Raised: false))
                    | @catch(static error => !error.WasCancelled, error => LooserTolerance.Match(
                        Some: looser => Scopes.Acquired(cut(solid, tools, looser)).Map(static made => (Pieces: made, Raised: true))
                            | @catch(static again => !again.WasCancelled, _ => IO.fail<(Seq<Brep> Pieces, bool Raised)>(error)),
                        None: () => IO.fail<(Seq<Brep> Pieces, bool Raised)>(error)))
                from pieces in IO.lift(() => exact.Pieces.Map(piece => (Brep: piece, Sources: Seq(0),
                    Cutters: Reached(exact.Raised ? LooserTolerance.IfNone(tolerance) : tolerance, solid, piece, tools))).Strict())
                select part with { Pieces = pieces, Raised = exact.Raised }).BracketFail();
    }

    private IO<Seq<Brep>> Closed(Brep solid, double tolerance, IO<Seq<Brep>> cut)
        => (from pieces in Scopes.Acquired(cut)
            from closed in IO.lift(() => Calls.Each(pieces, (piece, _) => Closed(solid.IsSolid, tolerance, piece)))
            select pieces).BracketFail();

    private Fin<Brep> Closed(bool closed, double tolerance, Brep piece)
        => Calls.Validated<Brep>(piece, nameof(GeometryBoolean)).Bind(valid => !closed || !ManifoldOnly || valid.IsSolid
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

    private IO<(Seq<(Brep Brep, Seq<int> Sources, Seq<int> Cutters)> Pieces, Seq<(int Source, Error Error)> Refused)> Merged(double tolerance, Seq<(int At, Brep Brep)> rows)
        => (rows, Planar.ToSeq()) switch {
            ([], _) => IO.pure((Pieces: Seq<(Brep Brep, Seq<int> Sources, Seq<int> Cutters)>(), Refused: Seq<(int Source, Error Error)>())),
            (_, [var plane, ..]) => (
                from made in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarUnion(rows.Map(static row => row.Brep), plane, tolerance)))
                from covered in IO.lift(() => Covered(tolerance, rows, made))
                select (Pieces: covered, Refused: Seq<(int Source, Error Error)>())).BracketFail(),
            ([var only], _) => GeometrySplit.Shells(only.Brep)
                .Map(parts => (Pieces: parts.Values.Map(piece => (Brep: piece, Sources: Seq(only.At), Cutters: Seq<int>())).Strict(), Refused: Seq<(int Source, Error Error)>())),
            _ => (
                from answer in BrepBooleans.Union(rows, tolerance, ManifoldOnly)
                from faults in IO.lift(() => answer.Faults + answer.Pieces.Choose(row => Closed(
                        rows.Filter(input => row.Sources.Exists(input.At.Equals)).ForAll(static input => input.Brep.IsSolid), tolerance, row.Brep)
                    .Match(Succ: static _ => Option<(Seq<int> Sources, Error Error)>.None, Fail: error => Some((row.Sources, Error: error)))).Strict())
                let blamed = toHashSet(faults.Bind(static fault => fault.Sources))
                let sorted = answer.Pieces.Partition(row => row.Sources.ForAll(blamed.Contains))
                from dropped in IO.lift(() => Calls.Disposed(sorted.First.Map(static row => row.Brep).Strict()))
                let kept = sorted.Second.Map(static row => (row.Brep, row.Sources, Cutters: Seq<int>())).Strict()
                let settled = toHashSet(kept.Bind(static piece => piece.Sources))
                select (Pieces: kept, Refused: rows.Map(static row => row.At).Filter(at => !settled.Contains(at)).Choose(at => Told(faults, at)).Strict())).BracketFail(),
        };

    private static Option<(int Source, Error Error)> Told(Seq<(Seq<int> Sources, Error Error)> faults, int source) {
        Seq<(Seq<int> Sources, Error Error)> named = faults.Filter(fault => fault.Sources.Exists(source.Equals)).Strict();
        Seq<Error> told = (named.IsEmpty ? faults.Filter(static fault => fault.Sources.IsEmpty) : named).Map(static fault => fault.Error).Strict();
        return Conversions.Present(!told.IsEmpty, (Source: source, Error: Error.Many(told)));
    }

    private static Fin<Seq<(Brep Brep, Seq<int> Sources, Seq<int> Cutters)>> Covered(double tolerance, Seq<(int At, Brep Brep)> rows, Seq<Brep> regions)
        => from owners in Calls.Each(rows, (row, _) => Calls.Each(toSeq(row.Brep.Faces), (face, _) =>
               face.InteriorPoint().Bind(point => regions.Map(static (region, index) => (Region: region, Index: index)).Find(held => Touches(tolerance, held.Region, point))
                   .Map(held => (Region: held.Index, row.At))
                   .ToFin(Fault.Of(RhinoReason.Missing, point, row.At)))))
           let byRegion = owners.Flatten().Distinct().ToLookup(static entry => entry.Region, static entry => entry.At)
           select regions.Map((region, index) => (Brep: region, Sources: toSeq(byRegion[index]).Strict(), Cutters: Seq<int>())).Strict();

    // --- [CUTS]

    private IO<Seq<Brep>> Outside(Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance) {
        return (cutters, Planar.ToSeq()) switch {
            ([], _) => Calls.Copied(solid).Map(static copy => Seq(copy)),
            (_, [var plane, ..]) => InTurn((piece, cutter) => Calls.Many(() => Brep.CreatePlanarDifference(piece, cutter.Brep, plane, tolerance), minimum: 0)),
            ([_], _) => Together(solid, cutters),
            _ => Together(solid, cutters) | @catch(static error => !error.WasCancelled, _ => InTurn((piece, cutter) => Together(piece, [cutter]))),
        };

        IO<Seq<Brep>> Together(Brep piece, Seq<(int At, Brep Brep)> tools) => Closed(piece, tolerance, BrepBooleans.Cut(SetOperation.Difference, piece, tools, tolerance, ManifoldOnly));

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
            _ => Closed(solid, tolerance, BrepBooleans.Cut(SetOperation.Intersection, solid, cutters, tolerance, ManifoldOnly)),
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

    // --- [PLANAR CURVES]

    private IO<Shapes<Curve>> OnCurves(double tolerance, Seq<Curve> sources, Seq<Curve> cutters) {
        Seq<Curve> curves = (sources + cutters).Strict();
        IO<Shapes<Curve>> union = Shapes<Curve>.Mapped(curves.Count, () => (Curve.CreateBooleanUnion(curves, tolerance, out int[] key), key));
        IO<Shapes<Curve>> intersection = PerFirst(first => Scopes.Transfer(cutters.Map(second =>
                Calls.Many(() => Curve.CreateBooleanIntersection(first, second, tolerance), minimum: 0)))
            .Map(static parts => parts.Filter(static rows => !rows.IsEmpty).Strict())
            .Using(
                parts => parts.Count > 1 ? Calls.Many(() => Curve.CreateBooleanUnion(parts.Flatten(), tolerance)) : IO.pure(parts.Flatten().Strict()),
                static (parts, outcome) => when(parts.Count > 1 || outcome.IsFail, IO.lift(() => Calls.Disposed(parts.Flatten()))).As()));
        IO<Shapes<Curve>> difference = PerFirst(first => cutters.IsEmpty
            ? Calls.Copied(first).Map(static copy => Seq(copy))
            : Calls.Many(() => Curve.CreateBooleanDifference(first, cutters, tolerance), minimum: 0));
        return Operation.Map(
                union: union,
                intersection: intersection,
                difference: difference,
                split: (from outside in Scopes.Acquired(difference)
                        from inside in Scopes.Acquired(intersection)
                        select new Shapes<Curve>(outside.Values + inside.Values) { Sources = outside.Sources + inside.Sources }).BracketFail())
            .Map(result => Operation == SetOperation.Union
                ? result with {
                    Refused = toSeq(Enumerable.Range(0, curves.Count).Except(result.Sources.Flatten()))
                        .Map(static input => (Seq(input), (Error)Fault.Of(RhinoReason.Declined, nameof(SetOperation.Union)))).Strict(),
                }
                : result with { Findings = result.Unused(sources.Count) });

        IO<Shapes<Curve>> PerFirst(Func<Curve, IO<Seq<Curve>>> step)
            => Scopes.Transfer(sources.Map(step)).Map(static groups => Shapes<Curve>.Sourced(groups, static pieces => new Shapes<Curve>(pieces)));
    }

    // --- [MESHES]

    private sealed record MeshAnswer(Result Outcome, Seq<Mesh> Pieces, Seq<Seq<int>> Sources, Seq<int> Open,
        Seq<(int First, int Second)> Unmerged, Seq<(int First, int Second)> Failed, Seq<Finding> Findings);

    private IO<Shapes<Mesh>> OnMeshes(Conditions conditions, Seq<Mesh> subjects, Seq<Mesh> cutters) {
        return (Cutting.SplitAtCoplanar is HostSetting.Kept && Cutting.CreateNgons is HostSetting.Kept, OverlapTolerance.IsNone) switch {
            _ when Operation != SetOperation.Union && cutters.IsEmpty => Untouched(),
            (true, _) when Native.Available => (
                from token in cancelToken
                from called in Scopes.Captured(() => Answered(conditions, subjects, cutters, token), static made => made.Map(static held => held.Pieces).IfFail([]).AsEnumerable())
                from complete in token.Active
                from answer in IO.lift(called)
                from settled in Settled(answer)
                select settled).BracketFail(),
            (true, true) when !Cutting.CompleteOpenCuts => Managed(),
            (_, true) when Operation == SetOperation.Split && !ResolveSelfIntersections => Split(),
            _ => IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.Unsupported, this)),
        };

        IO<Shapes<Mesh>> Untouched()
            => Scopes.Transfer(Operation.Map<Seq<Mesh>>(union: subjects + cutters, intersection: [], difference: subjects, split: subjects).Map(static mesh => Calls.Copied(mesh)))
                .Map(Shapes<Mesh>.Corresponding);

        IO<Shapes<Mesh>> Settled(MeshAnswer answer) {
            Seq<(Seq<int> At, Error Error)> refused = [
                .. answer.Failed.Map(static pair => (Seq(pair.First), Refusal([new Finding.FailedCutters([pair.Second])]))),
                .. answer.Unmerged.Bind(pair => Refused(pair.First, [new Finding.FailedCutters(From(pair.Second))])),
                .. answer.Pieces.Map(static (piece, index) => (Piece: piece, Index: index)).Filter(row => answer.Open.Exists(row.Index.Equals))
                    .Bind(row => Refused(row.Index, Finding.Locations((DefectKind.NakedEdges, MeshBoundary.Traced(row.Piece).Map(static rim => rim.Outline[0]).Strict())))),
            ];
            return answer.Outcome switch {
                Result.Success => IO.pure(new Shapes<Mesh>(answer.Pieces) { Sources = answer.Sources, Refused = refused })
                    .Map(made => made with { Findings = answer.Findings + made.Unused(subjects.Count + cutters.Count) }),
                Result.Nothing => IO.lift(() => Calls.Disposed(answer.Pieces)).Bind(_ => Untouched()).Map(copies => copies with { Findings = answer.Findings }),
                Result.Cancel or Result.CancelModelessDialog => IO.fail<Shapes<Mesh>>(Errors.Cancelled),
                _ => IO.fail<Shapes<Mesh>>(Refusal(answer.Findings + refused.Bind(static row => row.Error.Findings))),
            };

            Seq<int> From(int piece) => answer.Sources.At(piece).IfNone([]);

            Seq<(Seq<int> At, Error Error)> Refused(int piece, Seq<Finding> findings) {
                Error error = Refusal(findings);
                return From(piece).Map(source => (Seq(source), error)).Strict();
            }

            static Error Refusal(Seq<Finding> findings) => Fault.Of(RhinoReason.Declined, findings);
        }

        IO<Shapes<Mesh>> Managed()
            => Cutting.Options(conditions, () => new MeshBooleanOptions { RequestReport = true, ResolveSelfIntersections = ResolveSelfIntersections }).Bind(options =>
                (from answer in Scopes.Captured(Operation.Map<Func<(Mesh[] Meshes, Result Result, int[][] Map)>>(
                     union: () => (Mesh.CreateBooleanUnion(subjects + cutters, options, out Result result, out int[][] map), result, map),
                     intersection: () => (Mesh.CreateBooleanIntersection(subjects, cutters, options, out Result result, out int[][] map), result, map),
                     difference: () => (Mesh.CreateBooleanDifference(subjects, cutters, options, out Result result, out int[][] map), result, map),
                     split: () => (Mesh.CreateBooleanSplit(subjects, cutters, options, out Result result, out int[][] map), result, map)), static made => made.Meshes ?? [])
                 from complete in options.CancellationToken.Active
                 from pieces in Calls.Many(() => answer.Meshes ?? [], minimum: 0)
                 from sources in IO.lift(answer.Result is Result.Success && !pieces.IsEmpty ? Shapes.Owners(answer.Map, pieces.Count) : Seq<Seq<int>>())
                 from settled in Settled(new(answer.Result, pieces, sources,
                     Conversions.Rows(options.OpenResults),
                     Conversions.Rows(options.UnmergedResultPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                     Conversions.Rows(options.FailedInputPairs).Map(static pair => (pair.I, pair.J)).Strict(),
                     MeshCutting.Diagnostics(options)))
                 select settled).BracketFail()).Bracket();

        IO<Shapes<Mesh>> Split() {
            GeometrySplit.By cut = new(cutters) { Cutting = Cutting };
            return Scopes.Transfer(subjects.Map((mesh, index) => Scopes.Transfer(cut.Run<Mesh>(conditions.Part(index, subjects.Count), mesh), made => made.Values.IsEmpty
                    ? Calls.Copied(mesh).Map(copy => made with { Values = [copy] })
                    : IO.pure(made))))
                .Map(static rows => Shapes<Mesh>.Sourced(rows.Map(static row => row.Values), static made => new Shapes<Mesh>(made)) with {
                    Findings = rows.Bind(static row => row.Findings).Strict(),
                });
        }
    }

    private unsafe Fin<MeshAnswer> Answered(Conditions conditions, Seq<Mesh> subjects, Seq<Mesh> cutters, CancellationToken token) {
        rhino_mesh_boolean_kind kind = Operation.Map(
            union: rhino_mesh_boolean_kind.union, intersection: rhino_mesh_boolean_kind.intersection, difference: rhino_mesh_boolean_kind.difference, split: rhino_mesh_boolean_kind.split);
        nint[] firsts = [.. subjects.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
        nint[] seconds = [.. cutters.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
        using RowReceiver<Seq<(Mesh Piece, Seq<int> Sources, bool Open)>> pieces = RowReceiver.Geometry<rhino_mesh_boolean_result, (Mesh Piece, Seq<int> Sources, bool Open)>(this,
            static (row, made) => Calls.Validated<Mesh>(made.ValueUnsafe(), nameof(GeometryBoolean))
                .Map(piece => (piece, LanguageExt.Seq.createRange(new ReadOnlySpan<int>(row.sources, checked((int)row.source_count))), row.open)));
        using RowReceiver<Seq<rhino_mesh_boolean_fact>> facts = RowReceiver.Of<rhino_mesh_boolean_fact, rhino_mesh_boolean_fact>(this, static fact => fact);
        using RowReceiver<Seq<string>> log = RowReceiver.Of<rhino_text, string>(this, Native.Text);
        Fin<rhino_mesh_boolean_outcome> called = pieces.Explained(NativeCall.Watched(conditions.Progress.ValueUnsafe(), (_, share) => Native.Cancelable(cancellation => {
            fixed (nint* first = firsts)
            fixed (nint* second = seconds) {
                rhino_mesh_boolean request = new() {
                    first = (ON_Geometry**)first,
                    first_count = (nuint)firsts.Length,
                    second = (ON_Geometry**)second,
                    second_count = (nuint)seconds.Length,
                    kind = kind,
                    tolerance = conditions.Tolerances.MeshIntersection,
                    overlap_tolerance = OverlapTolerance.IfNone(conditions.Tolerances.MeshIntersection),
                    completes_open_cuts = Cutting.CompleteOpenCuts,
                    resolves_self_intersections = ResolveSelfIntersections,
                    cancellation = cancellation,
                    share = share,
                };
                rhino_mesh_boolean* stated = &request;
                return Native.Value<rhino_mesh_boolean_outcome>(this,
                    outcome => ModelingNative.rhino_mesh_boolean_create(stated, outcome, pieces.Rows, facts.Rows, log.Rows), subjects, cutters);
            }
        }, token), token));
        return from noted in facts.Take(called)
               from written in log.Take(called)
               from outcome in called.Bind(static value => Conversions.Known(value))
               from made in pieces.Take(called)
               select new MeshAnswer(outcome switch {
                   rhino_mesh_boolean_outcome.declined => Result.Failure,
                   rhino_mesh_boolean_outcome.unchanged => Result.Nothing,
                   rhino_mesh_boolean_outcome.changed => Result.Success,
               }, made.Map(static row => row.Piece).Strict(), made.Map(static row => row.Sources).Strict(),
                   made.Map(static (row, index) => Conversions.Present(row.Open, index)).Somes().Strict(),
                   Paired(noted, rhino_mesh_boolean_fact_kind.unmerged_pair),
                   Paired(noted, rhino_mesh_boolean_fact_kind.failed_pair),
                   MeshCutting.Diagnostics(noted.Filter(static fact => fact.kind is rhino_mesh_boolean_fact_kind.open_cut_end).Map(static fact => fact.point).Strict(),
                       written.Head.Bind(static text => Conversions.Present(text))));

        static Seq<(int First, int Second)> Paired(Seq<rhino_mesh_boolean_fact> noted, rhino_mesh_boolean_fact_kind held)
            => noted.Filter(fact => fact.kind == held).Map(static fact => (fact.first, fact.second)).Strict();
    }
}

file sealed record BooleanAnswer(Seq<(Brep Brep, Seq<int> Sources)> Pieces, Seq<(Seq<int> Sources, Error Error)> Faults);

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class BrepBooleans {
    internal static IO<BooleanAnswer> Union(Seq<(int At, Brep Brep)> inputs, double tolerance, bool manifoldOnly)
        => Answered(SetOperation.Union, inputs, [], tolerance, manifoldOnly, () => {
            Brep[]? made = Brep.CreateBooleanUnionWithIndexMap(inputs.Map(static input => input.Brep), tolerance, manifoldOnly, out int[][]? map);
            return made?.Zip(map ?? [], static (piece, owners) => (piece, owners));
        });

    internal static IO<Seq<Brep>> Cut(SetOperation operation, Brep solid, Seq<(int At, Brep Brep)> cutters, double tolerance, bool manifoldOnly) {
        Seq<Brep> tools = cutters.Map(static cutter => cutter.Brep).Strict();
        return (from answer in Answered(operation, [(0, solid)], cutters, tolerance, manifoldOnly, () => Plain()?.Select(static piece => (piece, System.Array.Empty<int>())))
                from accepted in IO.lift(answer.Faults.IsEmpty ? Fin.Succ(unit) : Error.Many(answer.Faults.Map(static fault => fault.Error)))
                select answer.Pieces.Map(static row => row.Brep).Strict()).BracketFail();

        Brep[]? Plain() => operation == SetOperation.Difference
            ? Brep.CreateBooleanDifferenceWithIndexMap([solid], tools, tolerance, manifoldOnly, out int[] _)
            : Brep.CreateBooleanIntersection([solid], tools, tolerance, manifoldOnly) switch {
                null => null,
                var made when Diagnosis.Located(tolerance, toSeq(made), DefectKind.LooseEdges).IsEmpty => made,
                var loose => Calls.Disposed(toSeq(loose)).Return(default(Brep[])),
            };
    }

    private static IO<BooleanAnswer> Answered(SetOperation operation, Seq<(int At, Brep Brep)> inputs, Seq<(int At, Brep Brep)> cutters,
        double tolerance, bool manifoldOnly, Func<IEnumerable<(Brep Piece, int[] Sources)>?> plain) {
        return Captured(Detailed)
            | @catch(static error => error.HasException<MissingMemberException>() || error.HasException<TypeLoadException>(), _ => Captured(() => plain() is { } made
                ? new BooleanAnswer(toSeq(made).Map(row => (row.Piece, From(row.Sources))).Strict(), [])
                : new BooleanAnswer([], [([], Declined([], []))])));

        static IO<BooleanAnswer> Captured(Func<BooleanAnswer> answer) => Scopes.Captured(answer, static made => made.Pieces.Map(static row => row.Brep).AsEnumerable());

        [MethodImpl(MethodImplOptions.NoInlining)]
        BooleanAnswer Detailed() {
            Seq<Brep> shapes = inputs.Map(static input => input.Brep).Strict();
            Seq<Brep> tools = cutters.Map(static cutter => cutter.Brep).Strict();
            BrepBooleanResults report = operation == SetOperation.Union
                ? BrepBoolean.Union(shapes, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false)
                : operation == SetOperation.Difference
                    ? BrepBoolean.Difference(shapes, tools, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false)
                    : BrepBoolean.Intersection(shapes, tools, tolerance, manifoldOnly, stopOnFirstError: false, tryLooserTolerance: false);
            Seq<(Seq<int> Sources, Error Error)> named = toSeq(report.Failures).Map<(Seq<int> Sources, Error Error)>(row => (
                toSeq(row.FirstSetIndices).Map(index => inputs[index].At).Strict(),
                Declined(row.SecondSetIndices, Finding.Locations(
                    (DefectKind.NakedEdges, Conversions.Rows(row.NakedEdgePoints)),
                    (DefectKind.BadIntersections, Conversions.Rows(row.BadIntersectionPoints)),
                    (DefectKind.NonManifoldEdges, Conversions.Rows(row.NonManifoldEdgePoints)))))).Strict();
            return new(
                toSeq(report.Results).Choose(row => Optional(row.Brep).Map(brep => (brep, From(row.FirstSetIndices)))).Strict(),
                named.IsEmpty && !report.Succeeded ? [([], Declined([], []))] : named);
        }

        Seq<int> From(int[] at) => (at is [] ? inputs : toSeq(at).Map(index => inputs[index])).Map(static input => input.At).Strict();

        Error Declined(int[] at, Seq<Finding> places) => Fault.Of(RhinoReason.Declined, places + (cutters, at) switch {
            ([var only], _) => [new Finding.FailedCutters([only.At])],
            (_, []) => Seq<Finding>(),
            _ => [new Finding.FailedCutters(toSeq(at).Map(index => cutters[index].At).Strict())],
        });
    }
}
