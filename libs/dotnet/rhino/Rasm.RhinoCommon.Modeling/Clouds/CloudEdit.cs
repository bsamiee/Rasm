using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CloudEdit : GeometryEdit<PointCloud> {
    public sealed record Normals(int Neighbors) : CloudEdit;

    public sealed record Subsample(int Points) : CloudEdit;

    public sealed record Merge(PointCloud Other) : CloudEdit;

    public sealed record Remove(Seq<int> Points) : CloudEdit;

    // --- [STEPS]

    public override Step<PointCloud> Stepped(Conditions conditions)
        => this switch {
            Normals { Neighbors: var count } => Step.Write<PointCloud>(cloud =>
                from valid in IO.lift(() => Fault.Unless(count > 0 && count <= cloud.Count, RhinoReason.OutOfRange, (count, cloud.Count)))
                from token in cancelToken
                let locations = cloud.GetPoints()
                from near in Search.Neighbors(cloud, toSeq(locations), new Proximity.Nearest(count))
                from fitted in IO.lift(() => Products.Each(toSeq(near.AsParallel().AsOrdered().WithCancellation(token)
                    .Select(indices => (Result: Plane.FitPlaneToPoints(indices.Select(index => locations[index]), out Plane plane), Normal: plane.ZAxis))
                    .ToArray()), static (fit, at) => Fault.Unless(fit.Result is PlaneFitResult.Success, RhinoReason.Declined, fit.Result, at).Map(_ => fit.Normal)))
                let normals = Oriented(fitted, locations, near, token)
                from written in IO.lift(() => normals.ForEach((normal, at) => cloud[at].Normal = normal))
                select unit),
            Subsample { Points: var count } => Step.Then<PointCloud>(cloud =>
                from valid in IO.lift(Fault.Unless(count >= 0, RhinoReason.OutOfRange, count))
                from token in cancelToken
                from sampled in Products.Of(() => cloud.GetRandomSubsample((uint)count, token, conditions.Progress.ValueUnsafe()))
                select sampled),
            Merge merge => Step.Write<PointCloud>(cloud => Products.OnGeometry([merge.Other], IO.lift(() => cloud.Merge(merge.Other)))),
            Remove remove => Step.At<PointCloud>(ComponentIndexType.PointCloudPoint, toSeq(remove.Points.Distinct()), static (cloud, held) => cloud.RemoveRange(held) == held.Count),
        };

    // --- [NORMALS]

    private static Vector3d[] Oriented(Seq<Vector3d> normals, Point3d[] locations, Seq<Seq<int>> near, CancellationToken token) {
        ILookup<int, (int To, double Sign)> tree = near
            .SelectMany(static (indices, at) => indices.Where(index => index != at).Select(index => (Low: int.Min(at, index), High: int.Max(at, index))))
            .Distinct()
            .Select(pair => new STaggedUndirectedEdge<int, double>(pair.Low, pair.High, normals[pair.Low] * normals[pair.High]))
            .ToUndirectedGraph<int, STaggedUndirectedEdge<int, double>>()
            .MinimumSpanningTreeKruskal(static edge => 1d - double.Abs(edge.Tag))
            .SelectMany(static edge => Seq((From: edge.Source, To: edge.Target, edge.Tag), (From: edge.Target, To: edge.Source, edge.Tag)))
            .ToLookup(static step => step.From, static step => (step.To, double.CopySign(1d, step.Tag)));

        Seq<(int At, Vector3d Normal)> Patch(int root) {
            token.ThrowIfCancellationRequested();
            Seq<(int At, Vector3d Normal)> patch = toSeq(SuperEnumerable.TraverseDepthFirst((At: root, Parent: -1, Sign: 1d),
                    node => tree[node.At].Where(child => child.To != node.Parent).Select(child => (At: child.To, Parent: node.At, Sign: node.Sign * child.Sign))))
                .Map(node => (node.At, Normal: normals[node.At] * node.Sign)).Strict();
            Point3d origin = locations[root];
            Point3d center = origin + patch.Fold(Vector3d.Zero, (sum, row) => sum + (locations[row.At] - origin)) / patch.Count;
            (int at, Vector3d normal) = patch.MaxBy(row => locations[row.At].DistanceToSquared(center));
            return normal * (locations[at] - center) < 0d ? patch.Map(static row => (row.At, -row.Normal)) : patch;
        }

        return toSeq(Enumerable.Range(0, locations.Length))
            .Fold((Seen: HashSet<int>(), Patches: Seq<Seq<(int At, Vector3d Normal)>>()), (forest, root) => {
                Seq<(int At, Vector3d Normal)> patch = forest.Seen.Contains(root) ? [] : Patch(root);
                return patch.IsEmpty ? forest : (forest.Seen.TryAddRange(patch.Map(static row => row.At)), forest.Patches.Add(patch));
            })
            .Patches.SelectMany(static patch => patch)
            .ToArrayByIndex(locations.Length, static row => row.At, static row => row.Normal);
    }
}
