using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum SceneInvalidation {
    None = 0,
    Light = 1 << 0,
    Environment = 1 << 1,
    Sun = 1 << 2,
    Skylight = 1 << 3,
    Ground = 1 << 4,
    RenderSettings = 1 << 5,
    Clipping = 1 << 6,
    Drafting = 1 << 7,
}

public enum ObjectChangeKind { Added, Moved, Modified, Removed }

public sealed record ObjectChange(
    Guid Id, ObjectChangeKind Kind, Option<string> Name, Option<BoundingBox> Before, Option<BoundingBox> After) {
    public Seq<BoundingBox> Bounds => (Before.ToSeq() + After.ToSeq()).Filter(static box => box.IsValid);
}

public sealed record DocumentChanges(HashMap<Guid, ObjectChange> Objects, SceneInvalidation Scene) {
    public static DocumentChanges Empty { get; } = new(HashMap<Guid, ObjectChange>(), SceneInvalidation.None);

    public bool IsEmpty => Objects.IsEmpty && !Global;

    public bool Global => Scene is not SceneInvalidation.None || Objects.Values.Any(static change =>
        !change.Before.Exists(static bounds => bounds.IsValid) && !change.After.Exists(static bounds => bounds.IsValid));

    public int Count => Objects.Count + (Global ? 1 : 0);

    public Seq<BoundingBox> Bounds => toSeq(Objects.Values).Bind(static change => change.Bounds).Strict();

    // --- [DIFFERENCES]

    public static DocumentChanges Between(DocumentStamp prior, DocumentStamp current)
        => ReferenceEquals(prior, current) ? Empty : Difference(prior, current, prior.Objects.Keys.Union(current.Objects.Keys), []);

    internal static DocumentChanges Difference(DocumentStamp prior, DocumentStamp current, System.Collections.Generic.IEnumerable<Guid> touched, HashMap<Guid, ObjectChange> existing) {
        HashMap<Guid, ObjectChange> changes = touched.Aggregate(existing, (held, id) => Change(id, prior.Objects.Find(id), current.Objects.Find(id))
            .Map(change => held.AddOrUpdate(id, change)).IfNone(() => held.Remove(id)));
        SceneInvalidation scene = prior.Scene.IsEmpty || current.Scene.IsEmpty
            ? prior.SceneCrc == current.SceneCrc ? SceneInvalidation.None : Enum.GetValues<SceneInvalidation>().Aggregate(SceneInvalidation.None, static (flags, kind) => flags | kind)
            : prior.Scene.Keys.Union(current.Scene.Keys).Aggregate(SceneInvalidation.None, (flags, kind) =>
                prior.Scene.Find(kind) == current.Scene.Find(kind) ? flags : flags | kind);
        return new DocumentChanges(changes, scene);
    }

    private static Option<ObjectChange> Change(Guid id, Option<ObjectFingerprint> before, Option<ObjectFingerprint> after)
        => (before.IsSome, after.IsSome, before == after) switch {
            (_, _, true) => None,
            (false, true, false) => Changed(id, ObjectChangeKind.Added, before, after),
            (true, false, false) => Changed(id, ObjectChangeKind.Removed, before, after),
            (true, true, false) => Changed(id,
                before.Exists(old => after.Exists(now => old.Bounds.IsValid && now.Bounds.IsValid
                    && old.Bounds.Diagonal == now.Bounds.Diagonal && old.Bounds.Center != now.Bounds.Center))
                    ? ObjectChangeKind.Moved : ObjectChangeKind.Modified,
                before, after),
            (false, false, false) => None,
        };

    private static Option<ObjectChange> Changed(Guid id, ObjectChangeKind kind, Option<ObjectFingerprint> before, Option<ObjectFingerprint> after)
        => new ObjectChange(id, kind, (after || before).Bind(static held => held.Name), before.Map(static held => held.Bounds), after.Map(static held => held.Bounds));
}

public sealed record ObjectFingerprint(uint Crc, Option<string> Name, BoundingBox Bounds);

public sealed record DocumentStamp(HashMap<Guid, ObjectFingerprint> Objects, uint SceneCrc) {
    public HashMap<SceneInvalidation, uint> Scene { get; init; }

    public static IO<DocumentStamp> Of(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Missing, doc.RuntimeSerialNumber).Map(_ => Captured(doc))).OnMainThread;

    public IO<DocumentChanges> ChangesIn(RhinoDoc doc) => Of(doc).Map(current => DocumentChanges.Between(this, current));

    // --- [CAPTURE]

    internal static DocumentStamp Captured(RhinoDoc doc) {
        Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read = Fingerprints(doc);
        return WithScene(new DocumentStamp(toHashMap(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        }).Where(Visible).Select(item => (item.Id, Fingerprint(item, read)))), 0u), SceneOf(doc));
    }

    internal static DocumentStamp Revised(RhinoDoc doc, DocumentStamp current, SceneRefresh batch) {
        Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read = Fingerprints(doc);
        DocumentStamp placed = batch.Objects.Fold(current, (stamp, id) => {
            Option<ObjectFingerprint> next = Optional(doc.Objects.FindId(id)).Filter(Visible).Map(item => Fingerprint(item, read));
            return next == stamp.Objects.Find(id) ? stamp : stamp with {
                Objects = next.Match(Some: changed => stamp.Objects.AddOrUpdate(id, changed), None: () => stamp.Objects.Remove(id)),
            };
        });
        return batch switch {
            { Scene: true } => WithScene(placed, SceneOf(doc)),
            { BoundsChanged: true, Objects.IsEmpty: false } => WithGround(doc, placed),
            _ => placed,
        };
    }

    private static DocumentStamp WithGround(RhinoDoc doc, DocumentStamp placed) {
        using RenderSettings settings = doc.RenderSettings;
        using GroundPlane ground = settings.GroundPlane;
        return ground.Enabled && ground.AutoAltitude
            ? WithScene(placed, placed.Scene.AddOrUpdate(SceneInvalidation.Ground, Ground(doc, ground)))
            : placed;
    }

    private static DocumentStamp WithScene(DocumentStamp stamp, HashMap<SceneInvalidation, uint> scene)
        => stamp.Scene == scene ? stamp : stamp with {
            Scene = scene,
            SceneCrc = scene.AsIterable().OrderBy(static entry => entry.Key).Aggregate(0u, static (crc, entry) =>
                RhinoMath.CRC32(RhinoMath.CRC32(crc, (int)entry.Key), unchecked((int)entry.Value))),
        };

    private static bool Visible(RhinoObject item) => item is { IsDeleted: false, Visible: true, IsInstanceDefinitionGeometry: false } and not LightObject;

    private static ObjectFingerprint Fingerprint(RhinoObject item, Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read) {
        (uint crc, BoundingBox bounds) = read(item);
        return new(crc, Conversions.Present(item.Name), bounds);
    }

    private static Func<RhinoObject, (uint Crc, BoundingBox Bounds)> Fingerprints(RhinoDoc doc) {
        System.Collections.Generic.Dictionary<Guid, (uint Crc, BoundingBox Bounds)> definitions = [];
        Func<RhinoObject, ObjectAttributes, uint, uint> attributes = AttributeReader(doc);
        return item => Placed(item, []);

        (uint Crc, BoundingBox Bounds) Placed(RhinoObject item, HashSet<Guid> ancestors) {
            GeometryBase geometry = item.Geometry;
            ObjectAttributes style = item.Attributes;
            uint crc = RhinoMath.CRC32(attributes(item, style, geometry.DataCRC(0u)), style.DrawColor(doc).ToArgb());
            uint appearance = MaterialCrc(item, MaterialCrc(item, crc, front: true), front: false);
            return item switch {
                InstanceObject { InstanceDefinition: { } definition } instance when !ancestors.Contains(definition.Id)
                    => Instance(appearance, instance.InstanceXform, definitions.TryGetValue(definition.Id, out (uint Crc, BoundingBox Bounds) known)
                        ? known : ReadDefinition(definition, ancestors)),
                _ => (appearance, geometry.GetBoundingBox(accurate: false)),
            };
        }

        (uint Crc, BoundingBox Bounds) ReadDefinition(InstanceDefinition definition, HashSet<Guid> ancestors) {
            HashSet<Guid> path = ancestors.Add(definition.Id);
            (uint Crc, BoundingBox Bounds) found = definition.GetObjects().OrderBy(static item => item.Id).Select(item => Placed(item, path))
                .Aggregate((Crc: 0u, Bounds: BoundingBox.Empty), static (held, next) =>
                    (RhinoMath.CRC32(held.Crc, unchecked((int)next.Crc)), BoundingBox.Union(held.Bounds, next.Bounds)));
            definitions.Add(definition.Id, found);
            return found;
        }

        static (uint Crc, BoundingBox Bounds) Instance(uint crc, Transform placement, (uint Crc, BoundingBox Bounds) definition)
            => (RhinoMath.CRC32(crc, unchecked((int)definition.Crc)), placement.TransformBoundingBox(definition.Bounds));
    }

    private static uint MaterialCrc(RhinoObject item, uint crc, bool front) {
        return Optional(item.GetRenderMaterial(front))
            .Map(paint => RhinoMath.CRC32(crc, unchecked((int)paint.RenderHash)))
            .IfNone(FromObjectMaterial);

        uint FromObjectMaterial() {
            using Material? material = item.GetMaterial(front);
            return material?.DataCRC(crc) ?? crc;
        }
    }

    private static unsafe Func<RhinoObject, ObjectAttributes, uint, uint> AttributeReader(RhinoDoc doc)
        => Native.Available
            ? (item, attributes, seed) => {
                uint crc;
                return DocumentNative.rhino_object_attributes_crc(doc.RuntimeSerialNumber, item.RuntimeSerialNumber, seed, &crc) is rhino_status.done
                    ? crc
                    : ArchivedAttributes(attributes, seed);
            }
    : static (_, attributes, seed) => ArchivedAttributes(attributes, seed);

    private static uint ArchivedAttributes(ObjectAttributes attributes, uint seed) {
        UInt128 digest = ComponentContent.Hash(attributes);
        return RhinoMath.CRC32(RhinoMath.CRC32(seed, unchecked((int)(ulong)(digest >> 64))), unchecked((int)(ulong)digest));
    }

    private static HashMap<SceneInvalidation, uint> SceneOf(RhinoDoc doc) {
        Func<RhinoObject, ObjectAttributes, uint, uint> attributes = AttributeReader(doc);
        using RenderSettings settings = doc.RenderSettings;
        using Sun sun = settings.Sun;
        using Skylight skylight = settings.Skylight;
        using GroundPlane ground = settings.GroundPlane;
        using LinearWorkflow linear = settings.LinearWorkflow;
        using Dithering dithering = settings.Dithering;
        using SafeFrame safe = settings.SafeFrame;
        uint lighting = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Light), hash => hash
            .Integer(settings.AmbientLight.ToArgb()).Integer(Convert.ToInt32(settings.UseHiddenLights))
            .Rows(toSeq(Conversions.Rows(doc.Lights).Filter(static item => !item.IsDeleted).OrderBy(static item => item.Id)),
                (held, item) => held.Id(item.Id).Integer(Convert.ToInt32(item.Visible))
                    .Integer(item.Attributes.DrawColor(doc).ToArgb()).Integer(attributes(item, item.Attributes, 0u))
                    .Integer(Lights.AppearanceKey(item.LightGeometry)))));
        uint environment = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Environment), hash => hash
            .Integer((int)settings.BackgroundStyle).Integer(settings.BackgroundColorTop.ToArgb()).Integer(settings.BackgroundColorBottom.ToArgb())
            .Integer(Convert.ToInt32(settings.TransparentBackground)).Integer(Convert.ToInt32(settings.ScaleBackgroundToFit))
            .Rows(toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>()), (held, usage) => held.Integer((int)usage)
                .Integer(Convert.ToInt32(settings.RenderEnvironmentOverride(usage)))
                .Id(settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering))
                .Integer(Optional(settings.RenderEnvironment(usage, RenderSettings.EnvironmentPurpose.ForRendering)).Map(static entry => entry.RenderHash).IfNone(0u)))));
        uint sky = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Skylight), hash => hash
            .Integer(Convert.ToInt32(skylight.Enabled)).Number(skylight.ShadowIntensity)));
        uint rendering = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.RenderSettings), hash => hash
            .Integer((int)doc.ModelUnitSystem).Integer(linear.Hash).Integer((int)dithering.Method).Integer(Convert.ToInt32(dithering.Enabled))
            .Integer(Convert.ToInt32(settings.DepthCue)).Integer(Convert.ToInt32(settings.FlatShade)).Integer(Convert.ToInt32(settings.RenderBackfaces))
            .Integer(Convert.ToInt32(settings.RenderPoints)).Integer(Convert.ToInt32(settings.RenderCurves)).Integer(Convert.ToInt32(settings.RenderIsoparams))
            .Integer(Convert.ToInt32(settings.RenderMeshEdges)).Integer(Convert.ToInt32(settings.RenderAnnotations))
            .Integer(Convert.ToInt32(safe.Enabled)).Integer(Convert.ToInt32(safe.PerspectiveOnly))
            .Integer(Convert.ToInt32(safe.LiveFrameOn)).Integer(Convert.ToInt32(safe.FieldsOn)).Integer(Convert.ToInt32(safe.ActionFrameOn))
            .Number(safe.ActionFrameXScale).Number(safe.ActionFrameYScale).Integer(Convert.ToInt32(safe.TitleFrameOn))
            .Number(safe.TitleFrameXScale).Number(safe.TitleFrameYScale)));
        uint clipping = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Clipping), hash => hash.Rows(
            toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                ObjectTypeFilter = ObjectType.ClipPlane, NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
            }).Where(static item => item.Visible).OrderBy(static item => item.Id)),
            (held, item) => held.Id(item.Id).Integer(attributes(item, item.Attributes, item.Geometry.DataCRC(0u))))));
        uint drafting = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Drafting), hash => hash
            .Number(doc.Linetypes.LinetypeScale)
            .Rows(toSeq(doc.Linetypes.Concat<ModelComponent>(doc.DimStyles).Concat(doc.HatchPatterns).Concat(doc.SectionStyles)
                .Where(static row => !row.IsDeleted).OrderBy(static row => row.Id)), static (held, row) => held.Id(row.Id).Integer(ComponentContent.Hash(row)))));
        return toHashMap(Seq((SceneInvalidation.Light, lighting), (SceneInvalidation.Environment, environment),
            (SceneInvalidation.Sun, uint.CreateTruncating(sun.Hash)), (SceneInvalidation.Skylight, sky), (SceneInvalidation.Ground, Ground(doc, ground)),
            (SceneInvalidation.RenderSettings, rendering), (SceneInvalidation.Clipping, clipping), (SceneInvalidation.Drafting, drafting)));
    }

    private static uint Ground(RhinoDoc doc, GroundPlane ground)
        => uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Ground), hash => hash
            .Integer(Convert.ToInt32(ground.Enabled)).Integer(Convert.ToInt32(ground.AutoAltitude)).Integer(Convert.ToInt32(ground.ShadowOnly))
            .Integer(Convert.ToInt32(ground.ShowUnderside)).Number(ground.Enabled && ground.AutoAltitude ? doc.Objects.BoundingBoxVisible.Min.Z : ground.Altitude)
            .Id(ground.MaterialInstanceId).Integer(Optional(doc.RenderMaterials.Find(ground.MaterialInstanceId)).Map(static material => material.RenderHash).IfNone(0u))
            .Number(ground.TextureOffset.X).Number(ground.TextureOffset.Y).Number(ground.TextureSize.X).Number(ground.TextureSize.Y).Number(ground.TextureRotation)));
}
