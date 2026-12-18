using System.Text;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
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

// --- [MODELS] --------------------------------------------------------------------------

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
}

public sealed record ObjectFingerprint(uint Crc, Option<string> Name, BoundingBox Bounds);

public sealed record DocumentStamp(HashMap<Guid, ObjectFingerprint> Objects, uint SceneCrc) {
    public HashMap<SceneInvalidation, uint> Scene { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DocumentMark(
    IO<DocumentChanges> read, HostEvent<DocumentChanges> changed, IO<DocumentStamp> stamp, HostEvent<DocumentStamp> stamped,
    Func<DocumentStamp, IO<Unit>> rebase, IO<Unit> rescan, IO<Unit> reset, IO<Unit> release) : IDisposable {
    private int _disposed;

    public IO<DocumentChanges> Read { get; } = read;
    public HostEvent<DocumentChanges> Changed { get; } = changed;
    public IO<DocumentStamp> Stamp { get; } = stamp;
    public HostEvent<DocumentStamp> Stamped { get; } = stamped;
    public IO<Unit> Rescan { get; } = rescan;
    public IO<Unit> Reset { get; } = reset;
    public IO<Unit> Release => IO.lift(() => Interlocked.Exchange(ref _disposed, 1) is 0).Bind(first => when(first, release).As()).Uninterrupted;
    public IO<Unit> Rebase(DocumentStamp baseline) => rebase(baseline);

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0) return;
        if (RhinoApp.IsOnMainThread) ignore(Session.Joined(release).IfFail(static error => Session.Failed(error, nameof(Dispose))));
        else ignore(Session.StartAsync(release, nameof(Dispose)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe partial class DocumentEvents {

    private static readonly SerializationOptions s_attributesArchive = new();

    private const ulong NativeTouchKinds =
        (1UL << (int)rhino_event_kind.update_object_mesh)
        | (1UL << (int)rhino_event_kind.user_data_transformed)
        | (1UL << (int)rhino_event_kind.decal_changed)
        | (1UL << (int)rhino_event_kind.object_texture_mapping_changed)
        | (1UL << (int)rhino_event_kind.custom_render_meshes_changed)
        | (1UL << (int)rhino_event_kind.rendering_settings_changed);

    private static readonly FrozenSet<rhino_rendering_info> s_sceneSettings = [
        rhino_rendering_info.dithering,
        rhino_rendering_info.custom_reflective_environment,
        rhino_rendering_info.rhino_settings,
        rhino_rendering_info.background_environment,
        rhino_rendering_info.custom_skylight_environment,
        rhino_rendering_info.gamma_linear_workflow,
        rhino_rendering_info.safe_frame,
        rhino_rendering_info.sun,
        rhino_rendering_info.skylight,
        rhino_rendering_info.ground_plane,
    ];

    private sealed record Refresh(HashSet<Guid> Objects, bool Rescan, bool Scene, bool BoundsChanged) {
        public static Refresh Empty { get; } = new([], Rescan: false, Scene: false, BoundsChanged: false);
        public static Refresh Full { get; } = new([], Rescan: true, Scene: true, BoundsChanged: true);
        public static Refresh SceneOnly { get; } = new([], Rescan: false, Scene: true, BoundsChanged: false);

        public Refresh Include(Refresh next)
            => Rescan || next.Rescan
                ? Full
                : new(Objects.Union(next.Objects), Rescan: false, Scene: Scene || next.Scene, BoundsChanged: BoundsChanged || next.BoundsChanged);
    }

    public static IO<DocumentStamp> Stamp(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(Reading(doc), RhinoReason.Missing, doc.RuntimeSerialNumber).Map(_ => Captured(doc))).OnMainThread;

    public static HostEvent<Unit> ModelChanged(RhinoDoc doc)
        => Touches(doc).Choose(static change => Conversions.Present(change.Rescan || !change.Objects.IsEmpty, unit))
            + UnitsChanged.In(doc).Signal();

    public static DocumentChanges Diff(DocumentStamp prior, DocumentStamp current)
        => ReferenceEquals(prior, current)
            ? DocumentChanges.Empty
            : Difference(prior, current, prior.Objects.Keys.Union(current.Objects.Keys), []);

    public static IO<DocumentChanges> Diff(RhinoDoc doc, DocumentStamp prior) => Stamp(doc).Map(current => Diff(prior, current));

    public static IO<DocumentMark> Since(RhinoDoc doc, Option<DocumentStamp> baseline = default)
        => (from opened in Stamp(doc)
            let basis = baseline.IfNone(opened)
            from marks in atomIO((Baseline: basis, Current: opened, Changes: Diff(basis, opened)))
            let apply = fun((Refresh batch) => IO.lift(() => {
                (DocumentStamp reference, DocumentStamp previous, DocumentChanges edits) = marks.Value;
                DocumentStamp current = batch.Rescan ? Captured(doc) : Revised(doc, previous, batch);
                DocumentChanges changes = ReferenceEquals(current, previous) ? edits
                    : batch.Rescan ? Diff(reference, current)
                    : Difference(reference, current, batch.Objects, edits.Objects);
                return (Baseline: reference, Current: current, Changes: changes);
            }).Bind(next => marks.SwapIO(_ => next)).Map(unit).OnMainThread)
            from watched in Scopes.Owned(
                from gather in MainLoop.Gathered(Refresh.Empty, static (Refresh held, Refresh item) => held.Include(item),
                    batch => when(IO.lift(() => Reading(doc)), apply(batch)).As())
                from attached in Touches(doc).Subscribe(batch => ignore(gather(batch).Run()))
                select unit)
            let changed = HostEvent.Of(marks).Choose(static mark => Some(mark.Changes)).Distinct(static _ => unit, static changes => changes)
            let stamped = HostEvent.Of(marks).Choose(static mark => Some(mark.Current)).Distinct(static _ => unit, static stamp => stamp)
            let rebase = fun((DocumentStamp reference) => marks.SwapIO(held => (reference, held.Current, Diff(reference, held.Current))).Map(unit).OnMainThread)
            let reset = from latest in Stamp(doc)
                        from stored in marks.SwapIO(_ => (latest, latest, DocumentChanges.Empty))
                        select unit
            select new DocumentMark(marks.ValueIO.Map(static mark => mark.Changes), changed, marks.ValueIO.Map(static mark => mark.Current), stamped,
                rebase, IO.lift(() => Fault.Unless(Reading(doc), RhinoReason.Missing, doc.RuntimeSerialNumber)).OnMainThread >> apply(Refresh.Full),
                reset.OnMainThread, watched.Release.OnMainThread)).OnMainThread;

    private static bool Reading(RhinoDoc doc) => RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber) is { IsClosing: false };

    private static HostEvent<Refresh> Touches(RhinoDoc doc) {
        HostEvent<RhinoObjectEventArgs> lifecycle = ObjectAdded.WithHeadless().In(doc) + ObjectUndeleted.WithHeadless().In(doc)
            + ObjectDeleted.WithHeadless().In(doc) + ObjectPurged.WithHeadless().In(doc);
        HostEvent<Refresh> local = lifecycle.Choose(static args => Touched(args.TheObject, args.ObjectId, boundsChanged: true))
            + ObjectReplacing.WithHeadless().In(doc).Choose(static args =>
                Touched(args.OldRhinoObject, args.ObjectId, boundsChanged: true)
                    .Bind(prior => Touched(args.NewRhinoObject, args.ObjectId, boundsChanged: true).Map(prior.Include)))
            + ObjectsTransformed.In(doc).Choose(static args => Some(Refresh.Empty with { Objects = toHashSet(args.ObjectIds + args.GripOwnerIds), BoundsChanged = true }))
            + AttributesChanged.In(doc).Choose(static args => Touched(args.RhinoObject, args.RhinoObject.Id, VisibilityChanged(args.OldAttributes, args.NewAttributes)));
        HostEvent<Refresh> content = ContentsChanged.In(doc).Choose(static args => Some(args.Kind is RenderContentKind.Environment ? Refresh.SceneOnly : Refresh.Full))
            + HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(args => Conversions.Present(
                    (args.Document ?? args.Content?.DocumentOwner)?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
                    args.Content is RenderEnvironment ? Refresh.SceneOnly : Refresh.Full));
        HostEvent<Unit> connected = LayersChanged.In(doc).Choose(static change => Conversions.Present(change.EventType is not (LayerTableEventType.Current or LayerTableEventType.Sorted), unit))
            + MaterialsChanged.In(doc).Choose(static change => Conversions.Present(change.EventType is not (MaterialTableEventType.Current or MaterialTableEventType.Sorted), unit))
            + BlocksChanged.In(doc).Choose(static change => Conversions.Present(change.EventType is not InstanceDefinitionTableEventType.Sorted, unit))
            + MappingChanged.In(doc).Signal() + WorksessionChanged.In(doc).Signal()
            + UndoRedone.In(doc).Choose(static change => Conversions.Present(change.IsEndUndo || change.IsEndRedo, unit))
            + LinetypesChanged.In(doc).Signal() + HatchPatternsChanged.In(doc).Signal() + DimensionStylesChanged.In(doc).Signal()
            + SectionStylesChanged.In(doc).Signal();
        HostEvent<Unit> globals = LightsChanged.In(doc).Signal() + PropertiesChanged.In(doc).Signal()
            + HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
                .Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit));
        return local + NativeTouches(doc) + content + connected.Choose(static _ => Some(Refresh.Full)) + globals.Choose(static _ => Some(Refresh.SceneOnly));
    }

    private static bool VisibilityChanged(ObjectAttributes? prior, ObjectAttributes? current)
        => prior is null || current is null || prior.Visible != current.Visible || prior.LayerIndex != current.LayerIndex || prior.Mode != current.Mode;

    private static HostEvent<Refresh> NativeTouches(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return new(nameof(NativeTouches), deliver => unitIO.Bind(_ => Native.Available
            ? EventWatches.Register(
                nameof(NativeTouches),
                new rhino_watch { kinds = NativeTouchKinds, headless = (rhino_headless_flags)HeadlessSources.All, answers = false },
                raised => {
                    if (raised->document != serial) return rhino_status.done;
                    Option<Refresh> next = raised->kind switch {
                        rhino_event_kind.update_object_mesh or rhino_event_kind.user_data_transformed or rhino_event_kind.decal_changed
                            => RaisedEvent.Found(raised->serial).Bind(static owner => Touched(owner, owner.Id, boundsChanged: false)),
                        rhino_event_kind.object_texture_mapping_changed or rhino_event_kind.custom_render_meshes_changed
                            => Some(RaisedEvent.Found(raised->serial).Bind(static owner => Touched(owner, owner.Id, boundsChanged: false)).IfNone(Refresh.Full)),
                        rhino_event_kind.rendering_settings_changed when s_sceneSettings.Contains((rhino_rendering_info)raised->value)
                            => Some(Refresh.SceneOnly),
                        _ => None,
                    };
                    return next.Iter(deliver).Return(rhino_status.done);
                })
            : Monoid.combine(s_renderPropertyEvents.Filter(static row => s_sceneSettings.Contains(row.Setting))
                    .Map(row => row.Changed.Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber == serial, Refresh.SceneOnly))))
                .Subscribe(deliver)));
    }

    private static Option<Refresh> Touched(RhinoObject? item, Guid id, bool boundsChanged) => item switch {
        LightObject => Refresh.SceneOnly,
        { IsInstanceDefinitionGeometry: true } => Refresh.Full,
        _ => Conversions.Present(id).Map(key => new Refresh(HashSet(key), Rescan: false, Scene: item is ClippingPlaneObject, BoundsChanged: boundsChanged)),
    };

    private static DocumentStamp Captured(RhinoDoc doc) {
        Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read = Fingerprints(doc);
        return WithScene(new DocumentStamp(toHashMap(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        }).Where(Visible).Select(item => (item.Id, Fingerprint(item, read)))), 0u), Scene(doc));
    }

    private static DocumentStamp Revised(RhinoDoc doc, DocumentStamp current, Refresh batch) {
        Func<RhinoObject, (uint Crc, BoundingBox Bounds)> read = Fingerprints(doc);
        DocumentStamp placed = batch.Objects.Fold(current, (stamp, id) => {
            Option<ObjectFingerprint> next = Optional(doc.Objects.FindId(id)).Filter(Visible).Map(item => Fingerprint(item, read));
            return next == stamp.Objects.Find(id) ? stamp : stamp with {
                Objects = next.Match(Some: changed => stamp.Objects.AddOrUpdate(id, changed), None: () => stamp.Objects.Remove(id)),
            };
        });
        if (batch.Scene) return WithScene(placed, Scene(doc));
        if (!batch.BoundsChanged || batch.Objects.IsEmpty) return placed;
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
        System.Collections.Generic.HashSet<Guid> ancestors = [];
        Func<RhinoObject, ObjectAttributes, uint, uint> attributes = AttributeReader(doc);
        return Placed;

        (uint Crc, BoundingBox Bounds) Placed(RhinoObject item) {
            GeometryBase geometry = item.Geometry;
            ObjectAttributes style = item.Attributes;
            uint crc = RhinoMath.CRC32(attributes(item, style, geometry.DataCRC(0u)), style.DrawColor(doc).ToArgb());
            uint appearance = MaterialCrc(item, MaterialCrc(item, crc, front: true), front: false);
            if (item is not InstanceObject { InstanceDefinition: { } definition } instance)
                return (appearance, geometry.GetBoundingBox(accurate: false));

            if (!definitions.TryGetValue(definition.Id, out (uint Crc, BoundingBox Bounds) nested)) {
                if (!ancestors.Add(definition.Id))
                    return (appearance, geometry.GetBoundingBox(accurate: false));
                nested = ReadDefinition(definition);
            }

            BoundingBox placed = nested.Bounds;
            placed.Transform(instance.InstanceXform);
            return (RhinoMath.CRC32(appearance, unchecked((int)nested.Crc)), placed);
        }

        (uint Crc, BoundingBox Bounds) ReadDefinition(InstanceDefinition definition) {
            try {
                RhinoObject[] children = definition.GetObjects();
                Array.Sort(children, static (left, right) => left.Id.CompareTo(right.Id));
                uint crc = 0u;
                BoundingBox bounds = BoundingBox.Empty;
                foreach (RhinoObject child in children) {
                    (uint childCrc, BoundingBox childBounds) = Placed(child);
                    crc = RhinoMath.CRC32(crc, unchecked((int)childCrc));
                    bounds = BoundingBox.Union(bounds, childBounds);
                }
                (uint Crc, BoundingBox Bounds) found = (crc, bounds);
                definitions.Add(definition.Id, found);
                return found;
            } finally {
                ignore(ancestors.Remove(definition.Id));
            }
        }
    }

    private static uint MaterialCrc(RhinoObject item, uint crc, bool front) {
        if (item.GetRenderMaterial(front) is { } paint) return RhinoMath.CRC32(crc, unchecked((int)paint.RenderHash));
        using Material? material = item.GetMaterial(front);
        return material?.DataCRC(crc) ?? crc;
    }

    private static Func<RhinoObject, ObjectAttributes, uint, uint> AttributeReader(RhinoDoc doc)
        => Native.Available
            ? (item, attributes, seed) => {
                uint crc;
                return DocumentNative.rhino_object_attributes_crc(doc.RuntimeSerialNumber, item.RuntimeSerialNumber, seed, &crc) is rhino_status.done
                    ? crc
                    : ArchivedAttributes(attributes, seed);
            }
    : static (_, attributes, seed) => ArchivedAttributes(attributes, seed);

    private static uint ArchivedAttributes(ObjectAttributes attributes, uint seed)
        => RhinoMath.CRC32(seed, Encoding.UTF8.GetBytes(attributes.ToJSON(s_attributesArchive)));

    private static HashMap<SceneInvalidation, uint> Scene(RhinoDoc doc) {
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
                .Where(static row => !row.IsDeleted).OrderBy(static row => row.Id)), static (held, row) => held.Id(row.Id).Text(row.ToJSON(options: null)))));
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

    private static DocumentChanges Difference(DocumentStamp prior, DocumentStamp current, System.Collections.Generic.IEnumerable<Guid> touched, HashMap<Guid, ObjectChange> existing) {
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
