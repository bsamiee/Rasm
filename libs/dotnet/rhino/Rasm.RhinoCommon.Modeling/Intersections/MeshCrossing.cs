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

public readonly union MeshCrossingSubject(Sets<Mesh>, Mesh);

public sealed record MeshCrossingShapes(params Seq<PolylineCurve> Values) : Shapes<PolylineCurve>(Values) {
    public Seq<PolylineCurve> Overlaps { get; init; }

    public Option<Mesh> OverlapMesh { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Overlaps, .. OverlapMesh.ToSeq()];
}

public sealed record MeshCrossing : IOperation<MeshCrossingSubject, MeshCrossingShapes> {
    public bool Overlaps { get; init; }

    public bool OverlapMesh { get; init; }

    public IO<MeshCrossingShapes> Run(Conditions conditions, MeshCrossingSubject meshes)
        => meshes is null ? IO.fail<MeshCrossingShapes>(Fault.Of(RhinoReason.Missing, nameof(meshes)))
            : Calls.OnGeometry(meshes switch { Mesh single => [single], Sets<Mesh> sets => [.. sets.All] },
                use(static () => new TextLog()).Bind(log => Crossed(conditions, meshes, log)).Bracket());

    private IO<MeshCrossingShapes> Crossed(Conditions conditions, MeshCrossingSubject meshes, TextLog log)
        => (from token in cancelToken
             from answer in Shapes.Captured(() => Intersected(conditions, meshes, log, token), static result => [result.Merged])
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
            Sets<Mesh>.Between between => Intersection.MeshMeshTwoSets(between.First, between.Second, tolerance, out curves, Overlaps, out overlaps, OverlapMesh, out merged, log, token, progress),
            Sets<Mesh> within => Intersection.MeshMesh(within.All, tolerance, out curves, Overlaps, out overlaps, OverlapMesh, out merged, log, token, progress),
        };
        return (accepted, curves, overlaps, merged);
    }
}

public sealed record MeshPairs {
    public bool Fast { get; init; }

    public IO<Seq<IntersectingMeshPair>> Run(Conditions conditions, Sets<Mesh> meshes)
        => Query(meshes, (first, second, log, token) => (
            Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, Fast, out IntersectingMeshPair[] pairs, log, token),
            Conversions.Rows(pairs)));

    public IO<bool> Any(Conditions conditions, Sets<Mesh> meshes)
        => Query(meshes, (first, second, log, token) => {
            bool found = Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, Fast, log, token);
            return (found, found);
        });

    private static IO<T> Query<T>(Sets<Mesh> meshes, Func<IEnumerable<Mesh>, IEnumerable<Mesh>?, TextLog, CancellationToken, (bool Found, T Result)> read) {
        Seq<GeometryBase> geometry = meshes.All.Map(static GeometryBase (mesh) => mesh).Strict();
        return Calls.OnGeometry(geometry,
            from token in cancelToken
            from built in IO.lift(() => Native.Available ? Search.Indexed(geometry, token) : unit)
            from answer in IO.lift(Fin<T> () => {
                using TextLog log = new();
                (IEnumerable<Mesh> first, IEnumerable<Mesh>? second) = meshes.Operands;
                (bool found, T result) = read(first, second, log, token);
                return token.IsCancellationRequested ? Errors.Cancelled : found ? result : Conversions.Unreported(log.ToString()).Map(_ => result);
            })
            select answer);
    }
}

public sealed record MeshClashes([property: Range(0d, double.MaxValue)] double Distance) {
    [Range(1, int.MaxValue)]
    public int MaximumEvents { get; init; } = 1;

    public IO<Seq<MeshClash>> Run(Sets<Mesh> meshes)
        => Calls.OnGeometry(meshes.All.Map(static GeometryBase (mesh) => mesh),
            from valid in IO.lift(Fault.Unless(Distance is >= 0d and < double.PositiveInfinity && MaximumEvents > 0, RhinoReason.OutOfRange, this))
            from token in cancelToken
            from clashes in meshes switch {
                Sets<Mesh>.Between between => IO.lift(() => Conversions.Rows(MeshClash.Search(between.First, between.Second, Distance, MaximumEvents))
                    .Filter(static clash => clash.MeshA is not null).Strict()),
                Sets<Mesh>.Within within =>
                    from items in IO.lift(() => toSeq(within.Items.Distinct<Mesh>(ReferenceEqualityComparer.Instance)).Strict())
                    from candidates in Search.Overlaps(new Sets<BoundingBox>.Within(items.Map(static mesh => mesh.GetBoundingBox(accurate: false))), Distance)
                    from events in IO.lift(() => toSeq(candidates.AsEnumerable()
                        .TakeWhile(_ => !token.IsCancellationRequested)
                        .SelectMany(pair => MeshClash.Search(items[pair.First], items[pair.Second], Distance, 1))
                        .Where(static clash => clash.MeshA is not null && clash.MeshB is not null)
                        .Take(MaximumEvents)).Strict())
                    select events,
            }
            from completed in token.Active
            select clashes);

    public IO<bool> Any(Sets<Mesh> meshes) => (this with { MaximumEvents = 1 }).Run(meshes).Map(static clashes => !clashes.IsEmpty);
}
