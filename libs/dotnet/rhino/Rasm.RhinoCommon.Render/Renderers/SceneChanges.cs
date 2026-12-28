using System.ComponentModel;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What changed since the last changes were taken, by the ids Rhino gives. A row without a value names what is gone")]
public sealed record SceneChanges {
    public static SceneChanges None { get; } = new();
    public Option<CameraView> View { get; init; }
    public Option<LinearWorkflow> Workflow { get; init; }

    [Description("Instances a person is dragging")]
    public HashMap<uint, Transform> Transforms { get; init; }

    [Description("Lights a person is dragging")]
    public HashMap<Guid, Light> DynamicLights { get; init; }
    public Option<RenderSettings> Settings { get; init; }
    public HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments { get; init; }
    public Option<SceneSkylight> Skylight { get; init; }
    public Option<Light> Sun { get; init; }
    public HashMap<Guid, Option<(Light Light, Option<uint> MaterialId)>> Lights { get; init; }

    [Description("Materials of instances that keep their mesh and place")]
    public HashMap<uint, uint> Materials { get; init; }
    public HashMap<Guid, Option<SceneMesh>> Meshes { get; init; }
    public HashMap<uint, Option<SceneInstance>> Instances { get; init; }
    public Option<SceneGround> Ground { get; init; }
    public HashMap<Guid, Option<SceneClip>> ClippingPlanes { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    internal Option<uint> Frame { get; init; }

    public bool IsEmpty => this == None;

    [Description("Whether light reaches the scene another way, so what a denoiser gathered no longer holds")]
    public bool Relights
        => Workflow.IsSome || Settings.IsSome || Skylight.IsSome || Sun.IsSome || Ground.IsSome || Display.IsSome
        || !DynamicLights.IsEmpty || !Environments.IsEmpty || !Lights.IsEmpty || !ClippingPlanes.IsEmpty;

    public SceneChanges Combine(SceneChanges later)
        => ReferenceEquals(later, None) ? this : ReferenceEquals(this, None) ? later : new() {
            View = later.View | View,
            Workflow = later.Workflow | Workflow,
            Transforms = Merged(Transforms.RemoveRange(later.Instances.Keys), later.Transforms),
            DynamicLights = Merged(DynamicLights.RemoveRange(later.Lights.Keys), later.DynamicLights),
            Settings = later.Settings | Settings,
            Environments = Merged(Environments, later.Environments),
            Skylight = later.Skylight | Skylight,
            Sun = later.Sun | Sun,
            Lights = Merged(Lights, later.Lights),
            Materials = Merged(Materials.RemoveRange(later.Instances.Keys), later.Materials),
            Meshes = Merged(Meshes, later.Meshes),
            Instances = Merged(Instances, later.Instances),
            Ground = later.Ground | Ground,
            ClippingPlanes = Merged(ClippingPlanes, later.ClippingPlanes),
            Display = later.Display | Display,
            Frame = later.Frame | Frame,
        };

    private static HashMap<TKey, T> Merged<TKey, T>(HashMap<TKey, T> earlier, HashMap<TKey, T> later)
        => (earlier.Count, later.Count) switch {
            (_, 0) => earlier,
            (0, _) => later,
            (var old, var fresh) when old <= fresh => later + earlier,
            _ => earlier.AddOrUpdateRange(later.AsIterable()),
        };
}

public sealed record SceneMesh(Mesh Mesh, Seq<TexturePlacement> Mappings, Transform OcsTransform, Option<ObjectAttributes> Attributes, Option<GeometryBase> Original) {
    internal MeshLandmarks Landmarks { get; init; } = MeshLandmarks.Unknown;
}

public sealed record SceneInstance(Guid MeshId, uint MaterialId, Transform Transform, Guid ObjectId, int Layer) {
    public Option<Guid> ParentId { get; init; }

    [Description("The same for every mesh of one object, which comes apart where its faces wear different materials")]
    public (Seq<Guid> Path, Guid Member) Whole { get; init; }
    public Option<ObjectAttributes> Attributes { get; init; }
    public Seq<Rhino.Render.ChangeQueue.MeshInstance.AncestryRecord> Ancestry { get; init; }
}

public sealed record SceneEnvironment(Guid Id, uint RenderHash);

public sealed record SceneGround(
    bool Enabled, double Altitude, bool IsShadowOnly, bool ShowUnderside, Option<uint> MaterialId, Vector2d TextureScale, Vector2d TextureOffset, double TextureRotation) {
    [Description("Takes points of the model to repeats of the texture, which Rhino scales and turns about the origin before it moves it. A scale of nothing counts as one")]
    public Transform Laid
        => Transform.Diagonal(1d / Span(TextureScale.X), 1d / Span(TextureScale.Y), 1d) * Transform.Rotation(-double.DegreesToRadians(TextureRotation), Point3d.Origin)
            * Transform.Translation(-TextureOffset.X, -TextureOffset.Y, 0d);

    [Description("Whether a camera sees its surface, from above, or from below where its underside shows")]
    public bool Shows(Point3d eye, Vector3d back, bool parallel) => Enabled && !IsShadowOnly && (ShowUnderside || (parallel ? back.Z : eye.Z - Altitude) > 0d);

    private static double Span(double scale) => scale > 0d ? scale : 1d;
}

public sealed record SceneSkylight(bool Enabled, bool UsesCustomEnvironment, double ShadowIntensity);

public sealed record SceneClip(Plane Plane, Option<double> Depth, ClipParticipation Participation) {
    public Option<ObjectAttributes> Attributes { get; init; }

    public bool Removes(Point3d point)
        => (point - Plane.Origin) * Plane.ZAxis is > 0d and var distance && distance <= Depth.IfNone(double.PositiveInfinity);

    public bool Clips(SceneInstance instance)
        => Participation switch {
            ClipParticipation.Everything => true,
            ClipParticipation.Only { Objects: var objects, Layers: var layers } => objects.Contains(instance.ObjectId) || layers.Contains(instance.Layer),
            ClipParticipation.Except { Objects: var objects, Layers: var layers } => !objects.Contains(instance.ObjectId) && !layers.Contains(instance.Layer),
        };
}

[Description("Where an instance stands, and where its present geometry stood in the pass before. Without that it has no past")]
public sealed record InstanceMotion(Transform Now, Option<Transform> Before) {
    [Description("Takes a point of the instance to where it was in the pass before, in units of the model")]
    public Option<Transform> Back => Now.TryGetInverse(out Transform inverse) ? Before.Map(before => before * inverse) : None;
}

internal sealed record MeshLandmarks(int Vertices, int Faces, Seq<Point3d> Points) {
    private const int Count = 8;

    internal static MeshLandmarks Unknown { get; } = new(0, 0, []);

    internal static MeshLandmarks Of(Mesh mesh) {
        int vertices = mesh.Vertices.Count;
        int picked = int.Min(vertices, Count);
        return new(vertices, mesh.Faces.Count, [.. Enumerable.Range(0, picked).Select(index => mesh.Vertices.Point3dAt((int)((long)index * vertices / picked)))]);
    }

    internal Option<Transform> From(MeshLandmarks moved) {
        return ReferenceEquals(this, moved) ? Some(Transform.Identity)
            : Vertices == moved.Vertices && Faces == moved.Faces && Points.Count >= 3 ? Fitted()
            : None;

        Option<Transform> Fitted() {
            int second = Farthest(point => point.DistanceTo(Points[0]));
            Line side = new(Points[0], Points[second]);
            int third = Farthest(point => side.DistanceTo(point, limitToFiniteSegment: false));
            Plane rest = new(Points[0], Points[second], Points[third]);
            Plane shifted = new(moved.Points[0], moved.Points[second], moved.Points[third]);
            Transform back = Transform.PlaneToPlane(shifted, rest);
            float reach = (float)(Points + moved.Points).Map(static point => point.MaximumCoordinate).Max(0d);
            double tolerance = 16d * (float.BitIncrement(reach) - reach);
            return rest.IsValid && shifted.IsValid && back.IsValid && Points.Zip(moved.Points, (to, from) => (back * from).DistanceTo(to) <= tolerance).All(identity)
                ? Some(back)
                : None;
        }

        int Farthest(Func<Point3d, double> distance) => Points.Map((point, index) => (Index: index, Distance: distance(point))).AsEnumerable().MaxBy(static row => row.Distance).Index;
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
        => toHashMap((toSeq(Changed.Keys) + toSeq(Settling)).Distinct().Choose(id => Poses.Find(id).Map(now => (id, new InstanceMotion(now.Transform,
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
