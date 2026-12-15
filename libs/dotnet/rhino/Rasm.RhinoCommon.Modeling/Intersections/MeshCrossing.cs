using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Sets<T> {
    public sealed record Within(Seq<T> Items) : Sets<T>;
    public sealed record Between(Seq<T> First, Seq<T> Second) : Sets<T>;

    internal Seq<T> All
        => this switch {
            Within within => within.Items,
            Between between => between.First + between.Second,
        };

    internal (IEnumerable<T> First, IEnumerable<T>? Second) Operands
        => this switch {
            Within within => (within.Items, null),
            Between between => (between.First, between.Second),
        };
}

public sealed record MeshCrossingShapes(params Seq<PolylineCurve> Values) : Shapes<PolylineCurve>(Values) {
    public Seq<PolylineCurve> Overlaps { get; init; }

    public Option<Mesh> OverlapMesh { get; init; }

    public override Seq<GeometryBase> Geometry
        => (base.Geometry + Overlaps.Map(static GeometryBase (overlap) => overlap) + OverlapMesh.ToSeq().Map(static GeometryBase (mesh) => mesh)).Strict();
}

public sealed record MeshCrossing : IOperation<Sets<Mesh>, MeshCrossingShapes> {
    public bool Overlaps { get; init; }

    public bool OverlapMesh { get; init; }

    public IO<MeshCrossingShapes> Run(Conditions conditions, Sets<Mesh> meshes)
        => Products.OnGeometry(meshes.All.Map(static GeometryBase (mesh) => mesh),
            from crossed in (from log in use(static () => new TextLog())
                             from token in cancelToken
                             from answered in IO.lift(() => meshes switch {
                                 Sets<Mesh>.Within within => (Accepted: Intersection.MeshMesh(within.Items, conditions.Tolerances.MeshIntersection, out Polyline[] polylines, Overlaps, out Polyline[] overlapped,
                                     OverlapMesh, out Mesh merged, log, token, conditions.Progress.ValueUnsafe()), Polylines: polylines, Overlaps: overlapped, Merged: merged),
                                 Sets<Mesh>.Between between => (Accepted: Intersection.MeshMeshTwoSets(between.First, between.Second, conditions.Tolerances.MeshIntersection, out Polyline[] polylines, Overlaps,
                                     out Polyline[] overlapped, OverlapMesh, out Mesh merged, log, token, conditions.Progress.ValueUnsafe()), Polylines: polylines, Overlaps: overlapped, Merged: merged),
                             })
                             select (Answer: answered, Log: log.ToString(), Token: token)).Bracket()
            from accepted in IO.lift(Settled(crossed.Answer.Accepted, crossed.Token, meshes))
            from mesh in Products.Maybe(() => crossed.Answer.Merged)
            select new MeshCrossingShapes(Conversions.Rows(crossed.Answer.Polylines).Map(static polyline => new PolylineCurve(polyline)).Strict()) {
                Overlaps = Conversions.Rows(crossed.Answer.Overlaps).Map(static polyline => new PolylineCurve(polyline)).Strict(),
                OverlapMesh = mesh,
                Findings = Conversions.Present(crossed.Log).Map(static text => (Finding)new Finding.Log(text)).ToSeq(),
            });

    private static Fin<Unit> Settled(bool accepted, CancellationToken token, object subject)
        => (accepted, token.IsCancellationRequested) switch {
            (_, true) => Errors.Cancelled,
            (true, false) => unit,
            (false, false) => Fault.Of(RhinoReason.Declined, subject),
        };
}

public abstract record MeshContact<TRow> {
    public abstract IO<Seq<TRow>> Run(Conditions conditions, Sets<Mesh> meshes);

    public abstract IO<bool> Any(Conditions conditions, Sets<Mesh> meshes);
}

public sealed record MeshPairs : MeshContact<IntersectingMeshPair> {
    public bool Fast { get; init; }

    public override IO<Seq<IntersectingMeshPair>> Run(Conditions conditions, Sets<Mesh> meshes)
        => from token in Indexed(meshes)
           from pairs in IO.lift(() => (Answered: Intersection.MeshMeshPredicate(meshes.Operands.First, meshes.Operands.Second, conditions.Tolerances.MeshIntersection, Fast, out IntersectingMeshPair[] pairs,
               textLog: null, token), Pairs: pairs, token.IsCancellationRequested) switch {
                   (_, _, true) => Fin.Fail<Seq<IntersectingMeshPair>>(Errors.Cancelled),
                   (_, var rows, false) => Fin.Succ(Conversions.Rows(rows)),
               })
           select pairs;

    public override IO<bool> Any(Conditions conditions, Sets<Mesh> meshes)
        => from token in Indexed(meshes)
           from any in IO.lift(() => (Answered: Intersection.MeshMeshPredicate(meshes.Operands.First, meshes.Operands.Second, conditions.Tolerances.MeshIntersection, Fast, textLog: null, token),
               token.IsCancellationRequested) switch {
                   (_, true) => Fin.Fail<bool>(Errors.Cancelled),
                   (var answered, false) => Fin.Succ(answered),
               })
           select any;

    private static IO<CancellationToken> Indexed(Sets<Mesh> meshes)
        => from token in cancelToken
           from built in IO.lift(() => Native.Available ? Search.Indexed(meshes.All.Map(static GeometryBase (mesh) => mesh), token) : unit)
           select token;
}

public sealed record MeshClashes([property: Range(0d, double.MaxValue)] double Distance) : MeshContact<MeshClash> {
    [Range(1, int.MaxValue)]
    public int MaximumEvents { get; init; } = 1;

    public override IO<Seq<MeshClash>> Run(Conditions conditions, Sets<Mesh> meshes)
        => from limits in IO.lift((
               Fault.Unless(Distance is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Distance),
               Fault.Unless(MaximumEvents >= 1, RhinoReason.OutOfRange, MaximumEvents)).Apply(static (_, _) => unit).As())
           from clashes in IO.lift(() => meshes switch {
               Sets<Mesh>.Within within => Distinct(within.Items, toSeq(MeshClash.Search(within.Items, within.Items, Distance, MaximumEvents))),
               Sets<Mesh>.Between between => toSeq(MeshClash.Search(between.First, between.Second, Distance, MaximumEvents)).Filter(static clash => clash.MeshA is not null).Strict(),
           })
           select clashes;

    public override IO<bool> Any(Conditions conditions, Sets<Mesh> meshes) => (this with { MaximumEvents = 1 }).Run(conditions, meshes).Map(static clashes => !clashes.IsEmpty);

    private static Seq<MeshClash> Distinct(Seq<Mesh> items, Seq<MeshClash> clashes) {
        FrozenDictionary<Mesh, int> at = items.Map(static (mesh, index) => (Mesh: mesh, Index: index)).ToFrozenDictionary(static row => row.Mesh, static row => row.Index, ReferenceEqualityComparer.Instance);
        return toSeq(clashes
                .Choose(clash => clash is { MeshA: { } first, MeshB: { } second } && !ReferenceEquals(first, second) && at.TryGetValue(first, out int one) && at.TryGetValue(second, out int other)
                    ? Some((Clash: clash, Pair: (int.Min(one, other), int.Max(one, other))))
                    : None)
                .DistinctBy(static row => row.Pair)
                .Select(static row => row.Clash))
            .Strict();
    }
}
