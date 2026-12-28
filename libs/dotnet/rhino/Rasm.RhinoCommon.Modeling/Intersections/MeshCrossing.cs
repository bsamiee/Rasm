using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union MeshCrossingSubject(Operands<Mesh>, Mesh);

public sealed record MeshCrossingShapes(params Seq<PolylineCurve> Values) : Shapes<PolylineCurve>(Values) {
    public Seq<PolylineCurve> Overlaps { get; init; }

    public Option<Mesh> OverlapMesh { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Overlaps, .. OverlapMesh.ToSeq()];
}

public sealed record MeshCrossing : IOperation<MeshCrossingSubject, MeshCrossingShapes> {
    public bool Overlaps { get; init; }

    public bool OverlapMesh { get; init; }

    public IO<MeshCrossingShapes> Run(Conditions conditions, MeshCrossingSubject meshes)
        => meshes switch {
            Mesh single => Operations.Detached(Seq(single), held => Logged(conditions, held[0])),
            Operands<Mesh> sets => sets.Detached(held => Logged(conditions, held)),
            null => IO.fail<MeshCrossingShapes>(Fault.Of(RhinoReason.Missing, nameof(meshes))),
        };

    private IO<MeshCrossingShapes> Logged(Conditions conditions, MeshCrossingSubject meshes)
        => use(static () => new TextLog()).Bind(log => Crossed(conditions, meshes, log)).Bracket();

    private IO<MeshCrossingShapes> Crossed(Conditions conditions, MeshCrossingSubject meshes, TextLog log)
        => (from token in cancelToken
            from answer in Scopes.Captured(() => Intersected(conditions, meshes, log, token), static result => [result.Merged])
            from active in token.Active
            let message = Conversions.Present(log.ToString())
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, meshes, inner: message.Map(static text => Error.New(text))))
            from merged in Calls.Maybe(() => answer.Merged)
            from curves in Scopes.Acquired(Calls.Many(() => Conversions.Rows(answer.Curves).Map(static line => new PolylineCurve(line)), minimum: 0))
            from overlaps in Scopes.Acquired(Calls.Many(() => Conversions.Rows(answer.Overlaps).Map(static line => new PolylineCurve(line)), minimum: 0))
            select new MeshCrossingShapes(curves) {
                Overlaps = overlaps,
                OverlapMesh = merged,
                Findings = message.Map(static Finding (text) => new Finding.Log(text)).ToSeq(),
            }).BracketFail();

    private (bool Accepted, Polyline[] Curves, Polyline[] Overlaps, Mesh? Merged) Intersected(Conditions conditions, MeshCrossingSubject meshes, TextLog log, CancellationToken token) {
        double tolerance = conditions.Tolerances.MeshIntersection;
        IProgress<double>? progress = conditions.Progress.ValueUnsafe();
        Polyline[] curves;
        Polyline[] overlaps;
        Mesh merged;
        bool accepted = meshes switch {
            Mesh single => single.GetSelfIntersections(tolerance, out curves, Overlaps, out overlaps, OverlapMesh, out merged, log, token, progress),
            Operands<Mesh> { Second.IsSome: true } sets => Intersection.MeshMeshTwoSets(sets.First, sets.Others, tolerance, out curves, Overlaps, out overlaps, OverlapMesh, out merged, log, token, progress),
            Operands<Mesh> within => Intersection.MeshMesh(within.First, tolerance, out curves, Overlaps, out overlaps, OverlapMesh, out merged, log, token, progress),
        };
        return (accepted, curves, overlaps, merged);
    }
}

public sealed record MeshPairs {
    public bool Fast { get; init; }

    public IO<Seq<IntersectingMeshPair>> Run(Conditions conditions, Operands<Mesh> meshes)
        => Query(meshes, (first, second, log, token) => (
            Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, Fast, out IntersectingMeshPair[] pairs, log, token),
            Conversions.Rows(pairs)));

    public IO<bool> Any(Conditions conditions, Operands<Mesh> meshes)
        => Query(meshes, (first, second, log, token) => {
            bool found = Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, Fast, log, token);
            return (found, found);
        });

    private static IO<T> Query<T>(Operands<Mesh> operands, Func<IEnumerable<Mesh>, IEnumerable<Mesh>?, TextLog, CancellationToken, (bool Found, T Result)> read)
        => operands.Detached(meshes =>
            from token in cancelToken
            from built in IO.lift(() => Native.Available ? Search.Indexed(meshes.Held, token) : unit)
            from answer in IO.lift(Fin<T> () => {
                using TextLog log = new();
                (bool found, T result) = read(meshes.First, meshes.Second.IsSome ? meshes.Others.AsEnumerable() : null, log, token);
                return token.IsCancellationRequested ? Errors.Cancelled : found ? result : Conversions.Unreported(log.ToString()).Map(_ => result);
            })
            select answer);
}

public sealed record MeshClashes([property: Range(0d, double.MaxValue)] double Distance) {
    [Range(1, int.MaxValue)]
    public int MaximumEvents { get; init; } = 1;

    public IO<Seq<(int First, int Second, Point3d Point, double Radius)>> Run(Operands<Mesh> operands)
        => operands.Detached(meshes =>
            from valid in IO.lift(Fault.Unless(Distance is >= 0d and < double.PositiveInfinity && MaximumEvents > 0, RhinoReason.OutOfRange, this))
            from token in cancelToken
            let first = Distinct(operands.First, meshes.First)
            let second = operands.Second.Map(others => Distinct(others, meshes.Others))
            from candidates in Search.Overlaps(Boxes(first), Distance, second.Map(Boxes))
            from clashes in IO.lift(() => toSeq(candidates.AsEnumerable()
                .TakeWhile(_ => !token.IsCancellationRequested)
                .Select(pair => (A: first[pair.First], B: second.IfNone(first)[pair.Second]))
                .Where(static pair => !ReferenceEquals(pair.A.Source, pair.B.Source))
                .SelectMany(pair => MeshClash.Search(pair.A.Mesh, pair.B.Mesh, Distance, 1)
                    .Where(static clash => clash.MeshA is not null && clash.MeshB is not null)
                    .Select(clash => (First: pair.A.Index, Second: pair.B.Index, Point: clash.ClashPoint, Radius: clash.ClashRadius)))
                .Take(MaximumEvents)).Strict())
            from completed in token.Active
            select clashes);

    public IO<bool> Any(Operands<Mesh> meshes) => (this with { MaximumEvents = 1 }).Run(meshes).Map(static clashes => !clashes.IsEmpty);

    private static Seq<(Mesh Source, Mesh Mesh, int Index)> Distinct(Seq<Mesh> sources, Seq<Mesh> meshes)
        => toSeq(sources.Index().DistinctBy<(int Index, Mesh Item), Mesh>(static row => row.Item, ReferenceEqualityComparer.Instance))
            .Map(row => (row.Item, meshes[row.Index], row.Index)).Strict();

    private static Seq<BoundingBox> Boxes(Seq<(Mesh Source, Mesh Mesh, int Index)> meshes) => meshes.Map(static row => row.Mesh.GetBoundingBox(accurate: false)).Strict();
}
