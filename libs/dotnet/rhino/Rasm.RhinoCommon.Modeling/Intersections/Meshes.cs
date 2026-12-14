using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Sets<T> {
    internal (IEnumerable<T> First, IEnumerable<T>? Second) Operands => Switch<(IEnumerable<T>, IEnumerable<T>?)>(
        within: static set => (set.Items, null), between: static set => (set.A, set.B));

    public sealed record Within(Seq<T> Items) : Sets<T>;

    public sealed record Between(Seq<T> A, Seq<T> B) : Sets<T>;
}

public sealed record MeshCrossings(Seq<Polyline> Polylines, Seq<Polyline> Overlaps, Option<Mesh> OverlapMesh, Option<string> Log);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshIntersections {

    // --- [CROSSINGS]

    public static IO<MeshCrossings> MeshMesh(Tolerances tolerances, Sets<Mesh> meshes, bool overlaps, bool overlapMesh, Option<IProgress<double>> progress)
        => meshes.Switch(
            (Tolerance: tolerances.MeshIntersection, Overlaps: overlaps, OverlapMesh: overlapMesh, Progress: progress.ValueUnsafe()),
            within: static (at, within) => Crossed((log, token) => (
                Intersection.MeshMesh(within.Items, at.Tolerance, out Polyline[] polylines, at.Overlaps, out Polyline[] overlapped, at.OverlapMesh, out Mesh merged, log, token, at.Progress),
                polylines, overlapped, merged)),
            between: static (at, between) => Crossed((log, token) => (
                Intersection.MeshMeshTwoSets(between.A, between.B, at.Tolerance, out Polyline[] polylines, at.Overlaps, out Polyline[] overlapped, at.OverlapMesh, out Mesh merged, log, token, at.Progress),
                polylines, overlapped, merged)));

    public static IO<Seq<IntersectingMeshPair>> Pairs(Tolerances tolerances, Sets<Mesh> meshes, bool fast)
        => IO.lift(env => {
            (IEnumerable<Mesh> first, IEnumerable<Mesh>? second) = meshes.Operands;
            return Intersection.MeshMeshPredicate(first, second, tolerances.MeshIntersection, fast, out IntersectingMeshPair[] pairs, textLog: null, env.Token)
                ? Conversions.Rows(pairs)
                : Seq<IntersectingMeshPair>();
        });

    public static IO<bool> Intersects(Tolerances tolerances, Sets<Mesh> meshes, bool fast)
        => IO.lift(env => {
            (IEnumerable<Mesh> first, IEnumerable<Mesh>? second) = meshes.Operands;
            return Intersection.MeshMeshPredicate(first, second, tolerances.MeshIntersection, fast, textLog: null, env.Token);
        });

    public static IO<Seq<Option<MeshClash>>> Clashes(Seq<Mesh> setA, Seq<Mesh> setB, double distance, int maxEvents)
        => IO.lift(() => toSeq(MeshClash.Search(setA, setB, distance, maxEvents)).Map(static clash => Optional(clash.MeshA).Map(_ => clash)).Strict());

    private static IO<MeshCrossings> Crossed(Func<TextLog, CancellationToken, (bool Accepted, Polyline[] Polylines, Polyline[] Overlaps, Mesh? OverlapMesh)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => from crossed in (from log in use(static () => new TextLog())
                            from answered in IO.lift(env => host(log, env.Token))
                            select (Answer: answered, Log: log.ToString())).Bracket()
           from accepted in Products.Accepted(() => crossed.Answer.Accepted, member, line)
           from mesh in Products.Maybe(() => crossed.Answer.OverlapMesh, member, line)
           select new MeshCrossings(Conversions.Rows(crossed.Answer.Polylines), Conversions.Rows(crossed.Answer.Overlaps), mesh, Conversions.Present(crossed.Log));

    // --- [POINTS]

    public static IO<Seq<(Point3d Point, int Index)>> Points(Func<(Point3d[]? Points, int[]? Indices)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => IO.lift(call).Bind(answered => IO.lift((Conversions.Required(answered.Points, member: member, line: line), Conversions.Required(answered.Indices, member: member, line: line))
            .Apply(static (points, indices) => (Points: points, Indices: indices)).As()
            .Bind(held => Fault.Unless(held.Points.Length == held.Indices.Length, RhinoReason.Mismatched, (member, line))
                .Map(_ => toSeq(held.Points.Zip(held.Indices)).Strict()))));
}
