using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Search;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Points {

    // --- [CLOUDS]

    public static IO<(PointCloud Above, PointCloud Below)> Split(PointCloud cloud, Plane plane)
        => from split in Products.Accepted(() => (cloud.Split(plane, out PointCloud? above, out PointCloud? below), (Above: above, Below: below)))
           from sides in Products.Transfer(Seq(Products.Of(() => split.Above), Products.Of(() => split.Below)))
           select (sides[0], sides[1]);

    // --- [NORMALS]

    public static IO<PointCloud> Normals(PointCloud cloud, int neighbours)
        => from estimated in IO.lift(env => Estimated(cloud, neighbours, env.Token))
           from copy in Products.Copied(cloud)
           from written in IO.lift(() => estimated.ForEach((normal, index) => copy[index].Normal = normal))
           select copy;

    private static Fin<Seq<Vector3d>> Estimated(PointCloud cloud, int neighbours, CancellationToken token) {
        Point3d[] locations = cloud.GetPoints();
        IEnumerable<int[]> found = RTree.PointCloudKNeighbors(cloud, locations, neighbours);
        using IDisposable? search = found as IDisposable;
        int[][] near = [.. found];
        (PlaneFitResult Result, Vector3d Normal)[] fitted = [.. near.AsParallel().AsOrdered().WithCancellation(token)
            .Select(indices => (Result: Plane.FitPlaneToPoints(System.Array.ConvertAll(indices, index => locations[index]), out Plane plane), Normal: plane.ZAxis))];
        return Products.Each(toSeq(fitted), static (fit, at) => Fault.Unless(fit.Result is PlaneFitResult.Success, RhinoReason.Declined, fit.Result, at).Map(_ => fit.Normal))
            .Map(normals => Oriented([.. normals], locations, near));
    }

    private static Seq<Vector3d> Oriented(Vector3d[] normals, Point3d[] locations, int[][] near) {
        UndirectedDepthFirstSearchAlgorithm<int, STaggedUndirectedEdge<int, double>> walk = new(
            near.SelectMany(static (indices, at) => indices.Where(index => index != at).Select(index => (Low: int.Min(at, index), High: int.Max(at, index))))
                .Distinct()
                .Select(pair => new STaggedUndirectedEdge<int, double>(pair.Low, pair.High, 1d - Math.Abs(normals[pair.Low] * normals[pair.High])))
                .ToUndirectedGraph<int, STaggedUndirectedEdge<int, double>>()
                .MinimumSpanningTreeKruskal(static edge => edge.Tag)
                .ToUndirectedGraph<int, STaggedUndirectedEdge<int, double>>());
        walk.TreeEdge += (_, step) => normals[step.Target] = normals[step.Source] * normals[step.Target] < 0d ? -normals[step.Target] : normals[step.Target];
        walk.Compute();
        Dictionary<int, int> patches = [];
        _ = walk.VisitedGraph.ConnectedComponents(patches);
        FrozenSet<int> inward = patches.GroupBy(static held => held.Value, static held => held.Key).Where(patch => Inward(normals, locations, [.. patch])).Select(static patch => patch.Key).ToFrozenSet();
        return toSeq(normals).Map((normal, at) => patches.TryGetValue(at, out int patch) && inward.Contains(patch) ? -normal : normal).Strict();
    }

    private static bool Inward(Vector3d[] normals, Point3d[] locations, int[] patch) {
        Point3d center = locations[patch[0]] + patch.Aggregate(Vector3d.Zero, (sum, at) => sum + (locations[at] - locations[patch[0]])) / patch.Length;
        int extreme = patch.MaxBy(at => locations[at].DistanceToSquared(center));
        return normals[extreme] * (locations[extreme] - center) < 0d;
    }
}
