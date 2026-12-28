namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record InstanceMotion(Transform Now, Option<Transform> Before);

internal sealed record MeshLandmarks(int Vertices, int Faces, ImmutableArray<Point3d> Points) {
    private const int Count = 8;

    internal static MeshLandmarks Unknown { get; } = new(0, 0, []);

    internal static MeshLandmarks Of(Mesh mesh) {
        int vertices = mesh.Vertices.Count;
        int picked = int.Min(vertices, Count);
        return new(vertices, mesh.Faces.Count, [.. Enumerable.Range(0, picked).Select(index => mesh.Vertices.Point3dAt((int)((long)index * vertices / picked)))]);
    }

    internal Option<Transform> From(MeshLandmarks moved) {
        return ReferenceEquals(this, moved) ? Some(Transform.Identity)
            : Vertices == moved.Vertices && Faces == moved.Faces && Points.Length >= 3 ? Fitted()
            : None;

        Option<Transform> Fitted() {
            int second = Farthest(point => point.DistanceTo(Points[0]));
            Line side = new(Points[0], Points[second]);
            int third = Farthest(point => side.DistanceTo(point, limitToFiniteSegment: false));
            Plane rest = new(Points[0], Points[second], Points[third]);
            Plane shifted = new(moved.Points[0], moved.Points[second], moved.Points[third]);
            Transform back = Transform.PlaneToPlane(shifted, rest);
            float reach = (float)Points.Concat(moved.Points).Max(static point => point.MaximumCoordinate);
            double tolerance = 16d * (float.BitIncrement(reach) - reach);
            return rest.IsValid && shifted.IsValid && back.IsValid && Points.Zip(moved.Points, (to, from) => (back * from).DistanceTo(to) <= tolerance).All(identity)
                ? Some(back)
                : None;
        }

        int Farthest(Func<Point3d, double> distance) => Points.Select((point, index) => (Index: index, Distance: distance(point))).MaxBy(static row => row.Distance).Index;
    }
}

internal sealed record InstancePose(Guid Mesh, uint Material, MeshLandmarks Landmarks, Transform Transform) {
    internal Option<Transform> Carrying(InstancePose now)
        => Material == now.Material ? Landmarks.From(now.Landmarks).Map(back => Transform * back) : None;
}

internal sealed record SceneMotion(
    HashMap<Guid, MeshLandmarks> Meshes, HashMap<uint, InstancePose> Poses, HashMap<uint, Option<InstancePose>> Changed, HashSet<uint> Settling) {
    internal static SceneMotion Of(SceneChanges world)
        => new SceneMotion([], [], [], []).After(world) with { Changed = [] };

    internal HashMap<uint, InstanceMotion> Motions
        => toHashMap(toSeq(Changed.Keys.AsEnumerable().Union(Settling)).Choose(id => Poses.Find(id).Map(now => (id, new InstanceMotion(now.Transform,
            Changed.Find(id).Match(Some: then => then.Bind(pose => pose.Carrying(now)), None: () => Some(now.Transform)))))));

    internal SceneMotion Drawn => this with { Changed = [], Settling = toHashSet(Changed.Keys) };

    internal SceneMotion After(SceneChanges changes) {
        HashMap<Guid, MeshLandmarks> meshes = changes.Meshes.AsIterable().Fold(Meshes, static (held, row) =>
            row.Value.Match(Some: mesh => held.AddOrUpdate(row.Key, mesh.Landmarks), None: () => held.Remove(row.Key)));
        HashMap<uint, InstancePose> remeshed = changes.Meshes.IsEmpty ? [] : Poses.Filter(pose => changes.Meshes.Find(pose.Mesh).Exists(static mesh => mesh.IsSome));
        HashMap<uint, InstancePose> reshaped = remeshed.AsIterable().Fold(Poses, (held, row) => held.SetItem(row.Key, row.Value with { Landmarks = meshes[row.Value.Mesh] }));
        HashMap<uint, InstancePose> placed = changes.Instances.AsIterable().Fold(reshaped, (held, row) => row.Value.Match(
            Some: instance => held.AddOrUpdate(row.Key,
                new InstancePose(instance.MeshId, instance.MaterialId, meshes.Find(instance.MeshId).IfNone(MeshLandmarks.Unknown), instance.Transform)),
            None: () => held.Remove(row.Key)));
        HashMap<uint, InstancePose> painted = changes.Materials.AsIterable().Fold(placed, static (held, row) => held.TrySetItem(row.Key, pose => pose with { Material = row.Value }));
        return this with {
            Meshes = meshes,
            Poses = changes.Transforms.AsIterable().Fold(painted, static (held, row) => held.TrySetItem(row.Key, pose => pose with { Transform = row.Value })),
            Changed = Seq(remeshed.Keys, changes.Instances.Keys, changes.Materials.Keys, changes.Transforms.Keys).Bind(static keys => toSeq(keys))
                .Fold(Changed, (held, id) => held.TryAdd(id, Poses.Find(id))),
        };
    }
}
