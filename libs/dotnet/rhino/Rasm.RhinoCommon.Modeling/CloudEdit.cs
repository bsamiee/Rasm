using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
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
                from normals in IO.lift(() => Estimated(cloud, count, conditions.Tolerances.Absolute, token))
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

    // --- [NORMALS]

    private static Fin<Vector3d[]> Estimated(PointCloud cloud, int count, double tolerance, CancellationToken token) {
        Point3d[] points = cloud.GetPoints() ?? [];
        return Fault.Unless(count > 0 && count <= points.Length, RhinoReason.OutOfRange, (count, points.Length)).Bind(_ => {
            int[] near = Nearest(cloud, points, count, token);
            Vector3d[] normals = new Vector3d[points.Length];
            ignore(Parallel.For(0, points.Length, new ParallelOptions { CancellationToken = token }, at =>
                normals[at] = Normal(System.Array.ConvertAll(near[(at * count)..((at + 1) * count)], index => points[index]))));
            Seq<int> flat = toSeq(normals.Index().Where(static row => row.Item.IsZero).Select(static row => row.Index)).Strict();
            return Fault.Unless(flat.IsEmpty, RhinoReason.Declined, flat).Map(_ => Outward(points, Aligned(normals, near, count, token), normals, token));
        });

        Vector3d Normal(Point3d[] near)
            => Plane.FitPlaneToPoints(near, out Plane plane) is PlaneFitResult.Success
                && (Line.TryFitLineToPoints(near, out Line line) ? line : new Line(near[0], near.MaxBy(near[0].DistanceToSquared))) is var axis
                && near.Any(point => axis.DistanceTo(point, limitToFiniteSegment: false) > tolerance)
                    ? plane.ZAxis
                    : Vector3d.Zero;
    }

    private static int[] Nearest(PointCloud cloud, Point3d[] points, int count, CancellationToken token) {
        int[] near = new int[checked(points.Length * count)];
        IEnumerable<int[]> found = RTree.PointCloudKNeighbors(cloud, points.TakeWhile(_ => !token.IsCancellationRequested), count);
        using IDisposable? tree = found as IDisposable;
        found.ForEach((row, at) => row.CopyTo(near, at * count));
        token.ThrowIfCancellationRequested();
        return near;
    }

    private static int[] Aligned(Vector3d[] normals, int[] near, int count, CancellationToken token) {
        const int Bends = 1024;
        int[] parent = [.. Enumerable.Range(0, normals.Length)];
        bool[] turned = new bool[normals.Length];
        int[] starts = new int[Bends + 1];
        int[] order = new int[near.Length];

        for (int slot = 0; slot < near.Length; slot++) starts[Bend(slot) + 1]++;
        for (int bend = 1; bend < starts.Length; bend++) starts[bend] += starts[bend - 1];
        for (int slot = 0; slot < near.Length; slot++) order[starts[Bend(slot)]++] = slot;
        token.ThrowIfCancellationRequested();
        foreach (int slot in order) Join(slot / count, near[slot]);
        token.ThrowIfCancellationRequested();
        return [.. normals.Select((normal, at) => {
            (int root, bool opposed) = Root(at);
            normals[at] = opposed ? -normal : normal;
            return root;
        })];

        int Bend(int slot) => int.Clamp((int)(Bends * (1d - double.Abs(normals[slot / count] * normals[near[slot]]))), 0, Bends - 1);

        void Join(int from, int to) {
            (int first, bool left) = Root(from);
            (int second, bool right) = Root(to);
            turned[second] = first != second && (left ^ right ^ (normals[from] * normals[to] < 0d));
            parent[second] = first;
        }

        (int Root, bool Opposed) Root(int at) {
            bool opposed = false;
            while (parent[at] != at) {
                turned[at] ^= turned[parent[at]];
                parent[at] = parent[parent[at]];
                opposed ^= turned[at];
                at = parent[at];
            }
            return (at, opposed);
        }
    }

    private static Vector3d[] Outward(Point3d[] points, int[] patches, Vector3d[] normals, CancellationToken token) {
        foreach (IGrouping<int, int> patch in Enumerable.Range(0, points.Length).GroupBy(at => patches[at])) {
            token.ThrowIfCancellationRequested();
            Point3d origin = points[patch.Key];
            Point3d center = origin + patch.Aggregate(Vector3d.Zero, (sum, at) => sum + (points[at] - origin)) / patch.Count();
            int far = patch.MaxBy(at => points[at].DistanceToSquared(center));
            bool inward = normals[far] * (points[far] - center) < 0d;
            foreach (int at in patch) normals[at] = inward ? -normals[at] : normals[at];
        }
        return normals;
    }
}
