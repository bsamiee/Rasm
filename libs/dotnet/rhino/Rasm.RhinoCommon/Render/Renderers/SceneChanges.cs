using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneChanges {
    public static SceneChanges None { get; } = new();
    public Option<CameraView> View { get; init; }
    public Option<LinearWorkflow> Workflow { get; init; }
    public HashMap<uint, Transform> Transforms { get; init; }
    public HashMap<Guid, Light> DynamicLights { get; init; }
    public Option<RenderSettings> Settings { get; init; }
    public HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments { get; init; }
    public Option<SceneSkylight> Skylight { get; init; }
    public Option<Light> Sun { get; init; }
    public HashMap<Guid, Option<SceneLight>> Lights { get; init; }
    public HashMap<uint, uint> Materials { get; init; }
    public HashMap<Guid, Option<SceneMesh>> Meshes { get; init; }
    public HashMap<uint, Option<SceneInstance>> Instances { get; init; }
    public Option<SceneGround> Ground { get; init; }
    public HashMap<Guid, Option<SceneClip>> ClippingPlanes { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    internal Option<uint> Frame { get; init; }

    public bool IsEmpty => this == None;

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

public sealed record SceneLight(Light Light, Option<uint> MaterialId);

public sealed record SceneMesh(Mesh Mesh, Seq<TexturePlacement> Mappings, Transform OcsTransform, Option<ObjectAttributes> Attributes, Option<GeometryBase> Original) {
    internal MeshLandmarks Landmarks { get; init; } = MeshLandmarks.Unknown;
}

public sealed record SceneInstance(Guid MeshId, uint MaterialId, Transform Transform, Guid ObjectId, int Layer) {
    public Option<Guid> ParentId { get; init; }
    public Option<ObjectAttributes> Attributes { get; init; }
    public Seq<SceneAncestor> Ancestry { get; init; }
}

public sealed record SceneAncestor(Guid ReferenceId, Guid DefinitionId, Option<ObjectAttributes> ReferenceAttributes, Transform Transform);

public sealed record SceneEnvironment(Guid Id, uint RenderHash) {
    public Seq<Guid> Instances { get; init; }
}

public sealed record SceneGround(
    bool Enabled, double Altitude, bool IsShadowOnly, bool ShowUnderside, Option<uint> MaterialId, Vector2d TextureScale, Vector2d TextureOffset, double TextureRotation);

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
