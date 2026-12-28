using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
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

public sealed record ObjectFingerprint(uint Crc, Option<string> Name, BoundingBox Bounds);

public sealed record ObjectChange(Option<ObjectFingerprint> Before, Option<ObjectFingerprint> After) {
    public Option<string> Name => (After || Before).Bind(static held => held.Name);

    public ObjectChangeKind Kind
        => Bounds switch {
            _ when Before.IsNone => ObjectChangeKind.Added,
            _ when After.IsNone => ObjectChangeKind.Removed,
            [var old, var now] when old.Diagonal == now.Diagonal && old.Center != now.Center => ObjectChangeKind.Moved,
            _ => ObjectChangeKind.Modified,
        };

    public Seq<BoundingBox> Bounds => (Before.ToSeq() + After.ToSeq()).Map(static held => held.Bounds).Filter(static box => box.IsValid);
}

public sealed record DocumentChanges(HashMap<Guid, ObjectChange> Objects, SceneInvalidation Scene) {
    public static DocumentChanges Empty { get; } = new([], SceneInvalidation.None);

    public bool IsEmpty => Objects.IsEmpty && !Global;

    public bool Global => Scene is not SceneInvalidation.None || Objects.Values.Any(static change => change.Bounds.IsEmpty);

    public int Count => Objects.Count + (Global ? 1 : 0);

    public Seq<BoundingBox> Bounds => toSeq(Objects.Values).Bind(static change => change.Bounds).Strict();

    public static DocumentChanges Between(DocumentStamp prior, DocumentStamp current)
        => ReferenceEquals(prior, current) ? Empty : Between(prior, current, prior.Objects.Keys.Union(current.Objects.Keys), []);

    internal static DocumentChanges Between(DocumentStamp prior, DocumentStamp current, System.Collections.Generic.IEnumerable<Guid> touched, HashMap<Guid, ObjectChange> known)
        => new(
            touched.Aggregate(known, (held, id) => (prior.Objects.Find(id), current.Objects.Find(id)) switch {
                var (before, after) when before == after => held.Remove(id),
                var (before, after) => held.AddOrUpdate(id, new ObjectChange(before, after)),
            }),
            prior.Scene.Keys.Union(current.Scene.Keys).Aggregate(SceneInvalidation.None, (flags, kind) => prior.Scene.Find(kind) == current.Scene.Find(kind) ? flags : flags | kind));
}

public sealed record DocumentStamp(HashMap<Guid, ObjectFingerprint> Objects, HashMap<SceneInvalidation, uint> Scene) {
    public static IO<DocumentStamp> Of(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Missing, doc.RuntimeSerialNumber).Map(_ => Captured(doc))).OnMainThread;

    // --- [CAPTURE]

    internal static DocumentStamp Captured(RhinoDoc doc) {
        Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read = Fingerprints(doc);
        return new(toHashMap(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        }).Where(Visible).Select(item => (item.Id, Fingerprint(item, read)))), SceneOf(doc));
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
        => stamp.Scene == scene ? stamp : stamp with { Scene = scene };

    private static bool Visible(RhinoObject item) => item is { IsDeleted: false, Visible: true, IsInstanceDefinitionGeometry: false } and not LightObject;

    private static ObjectFingerprint Fingerprint(RhinoObject item, Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read) {
        (uint crc, BoundingBox bounds) = read(item);
        return new(crc, Conversions.Present(item.Name), bounds);
    }

    private static Func<RhinoObject, (uint Crc, BoundingBox Bounds)> Fingerprints(RhinoDoc doc) {
        System.Collections.Generic.Dictionary<Guid, (uint Crc, BoundingBox Bounds)> definitions = [];
        return item => Placed(item, []);

        (uint Crc, BoundingBox Bounds) Placed(RhinoObject item, HashSet<Guid> ancestors) {
            GeometryBase geometry = item.Geometry;
            ObjectAttributes style = item.Attributes;
            uint crc = RhinoMath.CRC32(AttributesCrc(style, geometry.DataCRC(0u)), style.DrawColor(doc).ToArgb());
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

    private static uint AttributesCrc(ObjectAttributes attributes, uint seed = 0u) {
        UInt128 digest = ComponentContent.Hash(attributes);
        return RhinoMath.CRC32(RhinoMath.CRC32(seed, unchecked((int)(ulong)(digest >> 64))), unchecked((int)(ulong)digest));
    }

    private static HashMap<SceneInvalidation, uint> SceneOf(RhinoDoc doc) {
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
                    .Integer(item.Attributes.DrawColor(doc).ToArgb()).Integer(AttributesCrc(item.Attributes))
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
            (held, item) => held.Id(item.Id).Integer(AttributesCrc(item.Attributes, item.Geometry.DataCRC(0u))))));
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

internal sealed record SceneRefresh(HashSet<Guid> Objects, bool Rescan, bool Scene, bool BoundsChanged) {
    internal static SceneRefresh Empty { get; } = new([], Rescan: false, Scene: false, BoundsChanged: false);
    internal static SceneRefresh Full { get; } = new([], Rescan: true, Scene: true, BoundsChanged: true);
    internal static SceneRefresh SceneOnly { get; } = new([], Rescan: false, Scene: true, BoundsChanged: false);

    internal SceneRefresh Include(SceneRefresh next)
        => Rescan || next.Rescan
            ? Full
            : new(Objects.Union(next.Objects), Rescan: false, Scene: Scene || next.Scene, BoundsChanged: BoundsChanged || next.BoundsChanged);
}

public sealed class DocumentMark {
    private readonly RhinoDoc _document;
    private readonly Atom<(DocumentStamp Baseline, DocumentStamp Current, DocumentChanges Changes)> _marks;

    private DocumentMark(RhinoDoc document, DocumentStamp baseline, DocumentStamp current)
        => (_document, _marks) = (document, Atom(Compared(baseline, current)));

    private static (DocumentStamp Baseline, DocumentStamp Current, DocumentChanges Changes) Compared(DocumentStamp baseline, DocumentStamp current)
        => (baseline, current, DocumentChanges.Between(baseline, current));

    public IO<DocumentChanges> Read => _marks.ValueIO.Map(static mark => mark.Changes);

    public IO<DocumentStamp> Stamp => _marks.ValueIO.Map(static mark => mark.Current);

    [Description("Raised when the document no longer matches the last stamp, and when another baseline is set")]
    public HostEvent<DocumentChanges> Changed
        => HostEvent.Of(_marks).Distinct(static _ => unit, static mark => (mark.Baseline, mark.Current)).Choose(static mark => Some(mark.Changes));

    // --- [BASELINE]

    public static IO<DocumentMark> Since(RhinoDoc doc, Option<DocumentStamp> baseline = default)
        => (from opened in DocumentStamp.Of(doc)
            let mark = new DocumentMark(doc, baseline.IfNone(opened), opened)
            from watched in Touches(doc).PerTurn(SceneRefresh.Empty, static (held, next) => held.Include(next))
                .Within(batch => when(IO.lift(() => doc.IsLive), mark.Apply(batch)).As())
            select mark).OnMainThread;

    public IO<Unit> Rebase(DocumentStamp baseline) => _marks.SwapIO(held => Compared(baseline, held.Current)).Map(unit).OnMainThread;

    public IO<Unit> Reset => Rescan >> Stamp.Bind(Rebase);

    public IO<Unit> Rescan
        => IO.lift(() => Fault.Unless(_document.IsLive, RhinoReason.Missing, _document.RuntimeSerialNumber)).OnMainThread >> Apply(SceneRefresh.Full);

    private IO<Unit> Apply(SceneRefresh batch)
        => IO.lift(() => {
            (DocumentStamp baseline, DocumentStamp previous, DocumentChanges edits) = _marks.Value;
            DocumentStamp read = batch.Rescan ? DocumentStamp.Captured(_document) : DocumentStamp.Revised(_document, previous, batch);
            return read == previous ? (baseline, previous, edits)
                : batch.Rescan ? Compared(baseline, read)
                : (baseline, read, DocumentChanges.Between(baseline, read, batch.Objects, edits.Objects));
        }).Bind(next => _marks.SwapIO(_ => next)).Map(unit).OnMainThread;

    // --- [TOUCHES]

    internal static HostEvent<SceneRefresh> Touches(RhinoDoc doc) {
        HostEvent<SceneRefresh> objects =
            (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectUndeleted.In(doc) + DocumentEvents.ObjectDeleted.In(doc) + DocumentEvents.ObjectPurged.In(doc))
                .Choose(static args => Touched(args.TheObject, args.ObjectId, boundsChanged: true))
            + DocumentEvents.ObjectReplacing.In(doc).Choose(static args =>
                Touched(args.OldRhinoObject, args.ObjectId, boundsChanged: true)
                    .Bind(prior => Touched(args.NewRhinoObject, args.ObjectId, boundsChanged: true).Map(prior.Include)))
            + DocumentEvents.ObjectsTransformed.In(doc)
                .Choose(static args => Some(SceneRefresh.Empty with { Objects = toHashSet((args.Objects + args.GripOwners).Map(static row => row.Id)), BoundsChanged = true }))
            + DocumentEvents.AttributesChanged.In(doc)
                .Choose(static args => Touched(args.RhinoObject, args.RhinoObject.Id, VisibilityChanged(args.OldAttributes, args.NewAttributes)))
            + (DocumentEvents.ObjectMeshed.In(doc).Choose(static change => Restyled(change.Revision))
                + DocumentEvents.UserDataTransformed.In(doc).Choose(static change => Restyled(change.Revision))
                + DocumentEvents.DecalsChanged.In(doc).Choose(static change => Restyled(change.Revision))
                + DocumentEvents.ObjectMappingChanged.In(doc).Choose(static change => Some(Restyled(change.Revision).IfNone(SceneRefresh.Full)))
                + DocumentEvents.RenderMeshesChanged.In(doc).Choose(static change => Some(change.Revision.Bind(Restyled).IfNone(SceneRefresh.Full)))
                | HostEvent.Empty<SceneRefresh>());
        HostEvent<SceneRefresh> contents =
            DocumentEvents.ContentsChanged.In(doc).Choose(static args => Some(args.Kind is RenderContentKind.Environment ? SceneRefresh.SceneOnly : SceneRefresh.Full))
            + HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(args => Conversions.Present(
                    (args.Document ?? args.Content?.DocumentOwner)?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
                    args.Content is RenderEnvironment ? SceneRefresh.SceneOnly : SceneRefresh.Full));
        HostEvent<Unit> model = Monoid.combine(Seq(
            DocumentEvents.LayersChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not (LayerTableEventType.Current or LayerTableEventType.Sorted), unit)),
            DocumentEvents.MaterialsChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not (MaterialTableEventType.Current or MaterialTableEventType.Sorted), unit)),
            DocumentEvents.BlocksChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not InstanceDefinitionTableEventType.Sorted, unit)),
            DocumentEvents.UndoRedone.In(doc).Choose(static change => Conversions.Present(change.Stepped, unit)),
            DocumentEvents.MappingChanged.In(doc).Signal(),
            DocumentEvents.WorksessionChanged.In(doc).Signal(),
            DocumentEvents.LinetypesChanged.In(doc).Signal(),
            DocumentEvents.HatchPatternsChanged.In(doc).Signal(),
            DocumentEvents.DimensionStylesChanged.In(doc).Signal(),
            DocumentEvents.SectionStylesChanged.In(doc).Signal()));
        HostEvent<Unit> scene = DocumentEvents.LightsChanged.In(doc).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal() + RenderEvents.EnvironmentChosen.In(doc).Signal()
            + RenderEvents.SettingsChanged.In(doc).Choose(static change => Conversions.Present(change.Setting is not (RenderSetting.PostEffects or RenderSetting.RenderChannels), unit));
        return objects + contents + model.Choose(static _ => Some(SceneRefresh.Full)) + scene.Choose(static _ => Some(SceneRefresh.SceneOnly));
    }

    private static bool VisibilityChanged(ObjectAttributes? prior, ObjectAttributes? current)
        => prior is null || current is null || prior.Visible != current.Visible || prior.LayerIndex != current.LayerIndex || prior.Mode != current.Mode;

    private static Option<SceneRefresh> Restyled(ObjectRevision revision) => revision.Find().Bind(static owner => Touched(owner, owner.Id, boundsChanged: false));

    private static Option<SceneRefresh> Touched(RhinoObject? item, Guid id, bool boundsChanged) => item switch {
        LightObject => SceneRefresh.SceneOnly,
        { IsInstanceDefinitionGeometry: true } => SceneRefresh.Full,
        _ => Conversions.Present(id).Map(key => new SceneRefresh(HashSet(key), Rescan: false, Scene: item is ClippingPlaneObject, BoundsChanged: boundsChanged)),
    };
}
