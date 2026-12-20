using Rasm.RhinoCommon.Render.Materials;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SceneChange<T> where T : notnull {
    public sealed record Written(T Row) : SceneChange<T>;

    public sealed record Deleted : SceneChange<T>;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SceneBatch {
    public static SceneBatch Unchanged { get; } = new();

    public Option<ViewportInfo> View { get; init; }
    public Option<LinearWorkflow> Workflow { get; init; }
    public HashMap<uint, Transform> Transforms { get; init; }
    public HashMap<Guid, Light> DynamicLights { get; init; }
    public Option<RenderSettings> Settings { get; init; }
    public HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments { get; init; }
    public Option<SceneSkylight> Skylight { get; init; }
    public Option<Light> Sun { get; init; }
    public HashMap<Guid, SceneChange<(Light Light, Option<uint> MaterialId)>> Lights { get; init; }
    public HashMap<uint, uint> Materials { get; init; }
    public HashMap<Guid, SceneChange<SceneMesh>> Meshes { get; init; }
    public HashMap<uint, SceneChange<SceneInstance>> Instances { get; init; }
    public Option<SceneGround> Ground { get; init; }
    public HashMap<Guid, SceneChange<SceneClip>> ClippingPlanes { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    public SceneBatch Combine(SceneBatch later)
        => ReferenceEquals(later, Unchanged) ? this : ReferenceEquals(this, Unchanged) ? later : new() {
            View = later.View | View,
            Workflow = later.Workflow | Workflow,
            Transforms = Merged(Transforms, later.Transforms),
            DynamicLights = Merged(DynamicLights, later.DynamicLights),
            Settings = later.Settings | Settings,
            Environments = Merged(Environments, later.Environments),
            Skylight = later.Skylight | Skylight,
            Sun = later.Sun | Sun,
            Lights = Merged(Lights, later.Lights),
            Materials = Merged(Materials, later.Materials),
            Meshes = Merged(Meshes, later.Meshes),
            Instances = Merged(Instances, later.Instances),
            Ground = later.Ground | Ground,
            ClippingPlanes = Merged(ClippingPlanes, later.ClippingPlanes),
            Display = later.Display | Display,
        };

    private static HashMap<TKey, T> Merged<TKey, T>(HashMap<TKey, T> earlier, HashMap<TKey, T> later)
        => (earlier.Count, later.Count) switch {
            (_, 0) => earlier,
            (0, _) => later,
            (var old, var fresh) when old <= fresh => later + earlier,
            _ => earlier.AddOrUpdateRange(later.AsIterable()),
        };
}

public sealed record SceneMesh(Seq<Mesh> Meshes, Seq<TexturePlacement> Mappings, Transform OcsTransform, Option<ObjectAttributes> Attributes, Option<GeometryBase> Original);

public sealed record SceneInstance(Guid MeshId, uint MaterialId, Transform Transform, Option<Guid> RootId, Option<Guid> ParentId) {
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

public sealed record SceneClip(bool IsEnabled, Plane Plane, Seq<Guid> ViewIds, Option<ObjectAttributes> Attributes);
