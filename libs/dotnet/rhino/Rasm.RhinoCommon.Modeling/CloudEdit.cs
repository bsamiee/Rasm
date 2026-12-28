using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Intersections;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CloudHalves(Option<PointCloud> Above, Option<PointCloud> Below) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Above.ToSeq(), .. Below.ToSeq()];
}

public sealed record CloudCut(Plane Plane) : IOperation<PointCloud, CloudHalves> {
    public IO<CloudHalves> Run(Conditions conditions, PointCloud cloud)
        => Operations.Abandonable(Seq(cloud), held => IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane)).Bind(_ =>
            Shapes<PointCloud>.Accepted(() => (held[0].Split(Plane, out PointCloud? above, out PointCloud? below), [above, below]), Plane)
                .Map(static parts => new CloudHalves(parts[0], parts[1]))
            | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined), _ => held[0].AsReadOnlyListOfPoints()
                .Select(point => Plane.DistanceTo(point) > 0d).Distinct().Take(2).ToArray() switch {
                    [] => IO.pure(new CloudHalves(None, None)),
                    [true] => Calls.Copied(held[0]).Map(static copy => new CloudHalves(copy, None)),
                    [false] => Calls.Copied(held[0]).Map(static copy => new CloudHalves(None, copy)),
                    _ => IO.fail<CloudHalves>(Fault.Of(RhinoReason.Declined, Plane)),
                })));
}

public closed record CloudEdit : GeometryEdit<PointCloud> {
    public sealed record Positions(params Seq<(int At, ControlChange Change)> Changes) : CloudEdit;

    public sealed record Normals(int Neighbors) : CloudEdit;

    public sealed record Subsample(int Points) : CloudEdit;

    public sealed record Merge(PointCloud Other) : CloudEdit;

    public sealed record Remove(Seq<int> Points) : CloudEdit;

    internal override bool SelfContained => this is not (Positions or Merge);

    public override unsafe Step<PointCloud> Stepped(Conditions conditions)
        => this switch {
            Positions positions => Step.Write<PointCloud>(cloud => ControlChange.Moved(positions.Changes,
                at => Conversions.Within(at, cloud.Count).Map(_ => cloud[at].Location), (at, point) => ignore(cloud[at].Location = point)).Map(unit)),
            Normals { Neighbors: var count } => Step.Write<PointCloud>(cloud =>
                from token in cancelToken
                let locations = cloud.GetPoints()
                from near in Search.Neighbors(cloud, toSeq(locations), new Proximity.Nearest(count))
                from fitted in IO.lift(() => toSeq(near.AsParallel().AsOrdered().WithCancellation(token).Select((indices, at) => {
                    Point3d[] points = [.. indices.Select(index => locations[index])];
                    return Fault.Unless(Plane.FitPlaneToPoints(points, out Plane plane) is PlaneFitResult.Success
                        && (Line.TryFitLineToPoints(points, out Line line) ? line : new Line(points[0], points.MaxBy(points[0].DistanceToSquared))) is var axis
                        && points.Any(point => axis.DistanceTo(point, limitToFiniteSegment: false) > conditions.Tolerances.Absolute),
                        RhinoReason.Declined, indices, at).Map(_ => plane.ZAxis);
                }).ToArray()).Traverse(identity).As())
                let normals = Oriented(fitted, locations, near, token)
                from written in IO.lift(() => normals.ForEach((normal, at) => cloud[at].Normal = normal))
                select unit),
            Subsample { Points: < 0 and var count } => Step.Then<PointCloud>(_ => IO.fail<PointCloud>(Fault.Of(RhinoReason.OutOfRange, count))),
            Subsample sample => Step.Then<PointCloud>(cloud => Shapes<PointCloud>.Computed(token => cloud.GetRandomSubsample((uint)sample.Points, token, conditions.Progress.ValueUnsafe()))),
            Merge merge => Step.Write<PointCloud>(cloud => Calls.OnGeometry([merge.Other], IO.lift(() => cloud.Merge(merge.Other)))),
            Remove { Points.IsEmpty: true } => Step.Write<PointCloud>(static _ => unitIO),
            Remove remove => Step.At<PointCloud>(ComponentIndexType.PointCloudPoint, remove.Points, static (cloud, held) => {
                FrozenSet<int> removed = held.ToFrozenSet();
                int[] kept = [.. Enumerable.Range(0, cloud.Count).Where(index => !removed.Contains(index))];
                int[] hidden = cloud.ContainsHiddenFlags ? [.. kept.Index().Where(pair => cloud[pair.Item].Hidden).Select(static pair => pair.Index)] : [];
                cloud.ClearHiddenFlags();
                using (PointCloudUnsafeLock channels = cloud.GetUnsafeLock(writable: true)) {
                    Gathered(channels.PointArray(out int points), points, kept);
                    Gathered(channels.NormalArray(out int normals), normals, kept);
                    Gathered(channels.ColorArray(out int colors), colors, kept);
                    Gathered(channels.ValueArray(out int values), values, kept);
                }

                int count = cloud.RemoveRange(Enumerable.Range(kept.Length, removed.Count));
                hidden.ForEach(index => cloud[index].Hidden = true);
                return count == removed.Count;
            }),
        };

    private static unsafe void Gathered<T>(T* channel, int length, int[] kept) where T : unmanaged => kept.TakeWhile(index => index < length).ForEach((index, at) => channel[at] = channel[index]);

    private static Vector3d[] Oriented(Seq<Vector3d> normals, Point3d[] locations, Seq<Seq<int>> near, CancellationToken token) {
        STaggedUndirectedEdge<int, double>[] forest = [.. near
            .SelectMany(static (indices, at) => indices.Where(index => index != at).Select(index => (Low: int.Min(at, index), High: int.Max(at, index))))
            .Distinct()
            .Select(pair => new STaggedUndirectedEdge<int, double>(pair.Low, pair.High, normals[pair.Low] * normals[pair.High]))
            .ToUndirectedGraph<int, STaggedUndirectedEdge<int, double>>()
            .MinimumSpanningTreeKruskal(static edge => 1d - double.Abs(edge.Tag))];
        ForestDisjointSet<int> components = TopologyGraph.Partition(Enumerable.Range(0, locations.Length), forest.Select(static edge => (edge.Source, edge.Target)));
        ILookup<int, (int To, double Sign)> tree = forest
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

        return Enumerable.Range(0, locations.Length).DistinctBy(components.FindSet).SelectMany(root => Patch(root))
            .ToArrayByIndex(locations.Length, static row => row.At, static row => row.Normal);
    }
}
