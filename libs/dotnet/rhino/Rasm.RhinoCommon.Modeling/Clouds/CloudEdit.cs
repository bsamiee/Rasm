using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CloudEdit : GeometryEdit<PointCloud> {
    public sealed record Normals(int Neighbours) : CloudEdit;

    public sealed record Subsample(int Points) : CloudEdit;

    public sealed record Merge(PointCloud Other) : CloudEdit;

    public sealed record Remove(Seq<int> Points) : CloudEdit;

    // --- [STEPS]

    public override Step<PointCloud> Step(Conditions conditions)
        => this switch {
            Normals normals => Documents.Editing.Step.Write<PointCloud>(cloud =>
                from estimated in Estimated(cloud, normals.Neighbours)
                from written in IO.lift(() => estimated.ForEach((normal, index) => cloud[index].Normal = normal))
                select unit),
            Subsample subsample => Documents.Editing.Step.Then<PointCloud>(cloud =>
                from counted in IO.lift(() => Fault.Unless(subsample.Points >= 0, RhinoReason.OutOfRange, subsample.Points))
                from token in cancelToken
                from sampled in Products.Of(() => cloud.GetRandomSubsample((uint)subsample.Points, token, conditions.Progress.ValueUnsafe()))
                select sampled),
            Merge merge => Documents.Editing.Step.Write<PointCloud>(cloud => IO.lift(() => cloud.Merge(merge.Other))),
            Remove remove => Documents.Editing.Step.At<PointCloud>(ComponentIndexType.PointCloudPoint, toSeq(remove.Points.Distinct()), static (cloud, held) => cloud.RemoveRange(held) == held.Count),
        };

    // --- [NORMALS]

    private static IO<Seq<Vector3d>> Estimated(PointCloud cloud, int neighbours)
        => from token in cancelToken
           let locations = cloud.GetPoints()
           from found in IO.lift(() => RTree.PointCloudKNeighbors(cloud, locations, neighbours))
           from near in IO.lift(() => found.ToArray()).Ensuring(IO.lift(() => Optional(found as IDisposable).Iter(static search => search.Dispose())))
           from fitted in IO.lift(() => Products.Each(
               toSeq(near.AsParallel().AsOrdered().WithCancellation(token).Select(indices => (Result: Plane.FitPlaneToPoints(indices.Select(index => locations[index]), out Plane plane), Normal: plane.ZAxis)).ToArray()),
               static (fit, at) => Fault.Unless(fit.Result is PlaneFitResult.Success, RhinoReason.Declined, fit.Result, at).Map(_ => fit.Normal)))
           select Oriented(fitted, locations, near);

    private static Seq<Vector3d> Oriented(Seq<Vector3d> normals, Point3d[] locations, int[][] near) {
        ILookup<int, int> tree = near.SelectMany(static (indices, at) => indices.Where(index => index != at).Select(index => (Low: int.Min(at, index), High: int.Max(at, index))))
            .Distinct()
            .Select(pair => new STaggedUndirectedEdge<int, double>(pair.Low, pair.High, 1d - Math.Abs(normals[pair.Low] * normals[pair.High])))
            .ToUndirectedGraph<int, STaggedUndirectedEdge<int, double>>()
            .MinimumSpanningTreeKruskal(static edge => edge.Tag)
            .SelectMany(static edge => Seq((From: edge.Source, To: edge.Target), (From: edge.Target, To: edge.Source)))
            .ToLookup(static step => step.From, static step => step.To);
        return toSeq(toSeq(Enumerable.Range(0, normals.Count))
            .Fold((Seen: LanguageExt.HashSet<int>(), Rows: Seq<(int At, Vector3d Normal)>()), (state, root) => state.Seen.Contains(root)
                ? state
                : Joined(state, Outward(locations, toSeq(SuperEnumerable.TraverseDepthFirst((At: root, Parent: -1, Sign: 1d), node => tree[node.At]
                        .Where(child => child != node.Parent)
                        .Select(child => (At: child, Parent: node.At, Sign: (normals[node.At] * normals[child]) switch { < 0d => -node.Sign, _ => node.Sign }))))
                    .Map(node => (node.At, Normal: normals[node.At] * node.Sign))
                    .Strict())))
            .Rows
            .OrderBy(static row => row.At)
            .Select(static row => row.Normal))
            .Strict();
    }

    private static (LanguageExt.HashSet<int> Seen, Seq<(int At, Vector3d Normal)> Rows) Joined((LanguageExt.HashSet<int> Seen, Seq<(int At, Vector3d Normal)> Rows) state, Seq<(int At, Vector3d Normal)> patch)
        => (state.Seen.TryAddRange(patch.Map(static row => row.At)), state.Rows + patch);

    private static Seq<(int At, Vector3d Normal)> Outward(Point3d[] locations, Seq<(int At, Vector3d Normal)> patch) {
        Point3d center = locations[patch[0].At] + patch.Fold(Vector3d.Zero, (sum, row) => sum + (locations[row.At] - locations[patch[0].At])) / patch.Count;
        (int At, Vector3d Normal) extreme = patch.MaxBy(row => locations[row.At].DistanceToSquared(center));
        return (extreme.Normal * (locations[extreme.At] - center)) switch {
            < 0d => patch.Map(static row => (row.At, Normal: -row.Normal)).Strict(),
            _ => patch,
        };
    }
}
