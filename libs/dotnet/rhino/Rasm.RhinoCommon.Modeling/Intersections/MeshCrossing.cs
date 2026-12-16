using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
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

public readonly union MeshCrossingSubject(Sets<Mesh>, Mesh);

public sealed record MeshCrossingShapes(params Seq<PolylineCurve> Values) : Shapes<PolylineCurve>(Values) {
    public Seq<PolylineCurve> Overlaps { get; init; }

    public Option<Mesh> OverlapMesh { get; init; }

    public override Seq<GeometryBase> Geometry
        => (base.Geometry + Overlaps.Map(static GeometryBase (overlap) => overlap) + OverlapMesh.ToSeq().Map(static GeometryBase (mesh) => mesh)).Strict();
}

public sealed record MeshCrossing : IOperation<MeshCrossingSubject, MeshCrossingShapes> {
    public bool Overlaps { get; init; }

    public bool OverlapMesh { get; init; }

    public IO<MeshCrossingShapes> Run(Conditions conditions, MeshCrossingSubject meshes)
        => Products.OnGeometry(meshes switch { Mesh single => [single], Sets<Mesh> sets => sets.All.Map(static GeometryBase (mesh) => mesh) },
            from crossed in (from log in use(static () => new TextLog())
                             from token in cancelToken
                             from answered in IO.lift(() => meshes switch {
                                 Mesh single => (Accepted: single.GetSelfIntersections(conditions.Tolerances.MeshIntersection, out Polyline[] polylines, Overlaps, out Polyline[] overlapped,
                                     OverlapMesh, out Mesh merged, log, token, conditions.Progress.ValueUnsafe()), Polylines: polylines, Overlaps: overlapped, Merged: merged),
                                 Sets<Mesh>.Between between => (Accepted: Intersection.MeshMeshTwoSets(between.First, between.Second, conditions.Tolerances.MeshIntersection, out Polyline[] polylines, Overlaps,
                                     out Polyline[] overlapped, OverlapMesh, out Mesh merged, log, token, conditions.Progress.ValueUnsafe()), Polylines: polylines, Overlaps: overlapped, Merged: merged),
                                 Sets<Mesh> within => (Accepted: Intersection.MeshMesh(within.All, conditions.Tolerances.MeshIntersection, out Polyline[] polylines, Overlaps, out Polyline[] overlapped,
                                     OverlapMesh, out Mesh merged, log, token, conditions.Progress.ValueUnsafe()), Polylines: polylines, Overlaps: overlapped, Merged: merged),
                             })
                             select (Answer: answered, Log: log.ToString(), Token: token)).Bracket()
            from accepted in IO.lift(Settled(crossed.Answer.Accepted, meshes, crossed.Token))
            from mesh in Products.Maybe(() => crossed.Answer.Merged)
            select new MeshCrossingShapes(Conversions.Rows(crossed.Answer.Polylines).Map(static polyline => new PolylineCurve(polyline)).Strict()) {
                Overlaps = Conversions.Rows(crossed.Answer.Overlaps).Map(static polyline => new PolylineCurve(polyline)).Strict(),
                OverlapMesh = mesh,
                Findings = Conversions.Present(crossed.Log).Map(static text => (Finding)new Finding.Log(text)).ToSeq(),
            });

    private static Fin<Unit> Settled(bool accepted, object subject, CancellationToken token)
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
        => Indexed(meshes).Bind(token => IO.lift(() => Settled(
            Intersection.MeshMeshPredicate(meshes.Operands.First, meshes.Operands.Second, conditions.Tolerances.MeshIntersection, Fast, out IntersectingMeshPair[] pairs, textLog: null, token)
                ? Conversions.Rows(pairs)
                : [],
            token)));

    public override IO<bool> Any(Conditions conditions, Sets<Mesh> meshes)
        => Indexed(meshes).Bind(token => IO.lift(() => Settled(
            Intersection.MeshMeshPredicate(meshes.Operands.First, meshes.Operands.Second, conditions.Tolerances.MeshIntersection, Fast, textLog: null, token),
            token)));

    private static Fin<T> Settled<T>(T answer, CancellationToken token) => token.IsCancellationRequested ? Errors.Cancelled : answer;

    private static IO<CancellationToken> Indexed(Sets<Mesh> meshes)
        => from token in cancelToken
           from built in IO.lift(() => Native.Available ? Search.Indexed(meshes.All.Map(static GeometryBase (mesh) => mesh), token) : unit)
           select token;
}

public sealed record MeshClashes([property: Range(0d, double.MaxValue)] double Distance) : MeshContact<MeshClash> {
    [Range(1, int.MaxValue)]
    public int MaximumEvents { get; init; } = 1;

    public override IO<Seq<MeshClash>> Run(Conditions conditions, Sets<Mesh> meshes)
        => IO.lift(() => Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, this).Map(_ => meshes switch {
            Sets<Mesh>.Within within => Distinct(within.Items, toSeq(MeshClash.Search(within.Items, within.Items, Distance, MaximumEvents))),
            Sets<Mesh>.Between between => toSeq(MeshClash.Search(between.First, between.Second, Distance, MaximumEvents)).Filter(static clash => clash.MeshA is not null).Strict(),
        }));

    public override IO<bool> Any(Conditions conditions, Sets<Mesh> meshes) => (this with { MaximumEvents = 1 }).Run(conditions, meshes).Map(static clashes => !clashes.IsEmpty);

    private static Seq<MeshClash> Distinct(Seq<Mesh> items, Seq<MeshClash> clashes) {
        FrozenDictionary<Mesh, int> at = items.Map(static (mesh, index) => (Mesh: mesh, Index: index)).ToFrozenDictionary(static Mesh (row) => row.Mesh, static row => row.Index, ReferenceEqualityComparer.Instance);
        return toSeq(clashes
                .Choose(clash => clash is { MeshA: { } first, MeshB: { } second } && !ReferenceEquals(first, second) && at.TryGetValue(first, out int one) && at.TryGetValue(second, out int other)
                    ? Some((Clash: clash, Pair: (int.Min(one, other), int.Max(one, other))))
                    : None)
                .DistinctBy(static row => row.Pair)
                .Select(static row => row.Clash))
            .Strict();
    }
}
