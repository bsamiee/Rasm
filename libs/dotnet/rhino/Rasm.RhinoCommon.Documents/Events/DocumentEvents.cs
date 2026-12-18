using System.Collections.Concurrent;
using System.Text;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderMeshChange {
    SingleObject = (int)rhino_render_mesh_change.single_object,
    WholeDocument = (int)rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (int)rhino_render_mesh_change.document_render_meshes,
}

[Flags]
public enum SceneInvalidation {
    None = 0,
    Light = 1 << 0,
    Environment = 1 << 1,
    Sun = 1 << 2,
    Skylight = 1 << 3,
    Ground = 1 << 4,
}

public enum ObjectChangeKind { Added, Moved, Modified, Removed }

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectEvent {
    public sealed record MeshUpdated(RhinoObject Owner, MeshType Mesh) : ObjectEvent;

    public sealed record Replaced(Option<RhinoObject> Deleted, RhinoObject Added) : ObjectEvent;

    public sealed record SelectionChanged(RhinoDoc Document, Seq<RhinoObject> Selected, Seq<RhinoObject> Deselected, bool Cleared) : ObjectEvent;

    public sealed record UserDataTransformed(RhinoObject Owner) : ObjectEvent;

    public sealed record CustomRenderMeshesChanged(RhinoDoc Document, Option<RhinoObject> Owner, RenderMeshChange Change) : ObjectEvent;

    public sealed record TextureMappingChanged(RhinoDoc Document, Guid Id, Option<RhinoObject> Owner) : ObjectEvent;

    public sealed record DecalChanged(RhinoObject Owner, Option<uint> Crc, Option<uint> Previous) : ObjectEvent;

    public static EventFamily<ObjectEvent> Events { get; } = new(nameof(ObjectEvent),
        static change => change switch {
            MeshUpdated { Owner: var owner } => Conversions.Serial(owner.Document),
            Replaced { Added: var added } => Conversions.Serial(added.Document),
            SelectionChanged { Document: var document } => Conversions.Serial(document),
            UserDataTransformed { Owner: var owner } => Conversions.Serial(owner.Document),
            CustomRenderMeshesChanged { Document: var document } => Conversions.Serial(document),
            TextureMappingChanged { Document: var document } => Conversions.Serial(document),
            DecalChanged { Owner: var owner } => Conversions.Serial(owner.Document),
        },
        EventRow.Of<ObjectEvent, MeshUpdated>(rhino_event_kind.update_object_mesh,
            static raised => from owner in raised.Object select new MeshUpdated(owner, (MeshType)raised.Value)),
        EventRow.Of<ObjectEvent, Replaced>(rhino_event_kind.object_replaced,
            static raised => from added in raised.Object select new Replaced(RaisedEvent.Found(raised.Previous), added)),
        EventRow.Of<ObjectEvent, SelectionChanged>(rhino_event_kind.change_object_select_state,
            static raised => from document in raised.Document
                             let selected = raised.Numbers.Take(raised.Split).Choose(RaisedEvent.Found).Strict()
                             let deselected = raised.Numbers.Skip(raised.Split).Choose(RaisedEvent.Found).Strict()
                             where !(selected.IsEmpty && deselected.IsEmpty)
                             select new SelectionChanged(document, selected, deselected, Cleared: false)) with {
            Fallback = Some(((HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                        + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                    .Choose(static args => Optional(args.Document).Map(document => (args.Selected, Objects: Conversions.Rows(args.RhinoObjects)) switch {
                        (true, var objects) => new SelectionChanged(document, objects, [], Cleared: false),
                        (false, var objects) => new SelectionChanged(document, [], objects, Cleared: false),
                    }))
                + HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                    .Choose(static args => Optional(args.Document).Map(static document => new SelectionChanged(document, [], [], Cleared: true))))
                .Choose(static selection => Some<ObjectEvent>(selection))),
        },
        EventRow.Of<ObjectEvent, UserDataTransformed>(rhino_event_kind.user_data_transformed,
            static raised => from owner in raised.Object select new UserDataTransformed(owner)),
        EventRow.Of<ObjectEvent, CustomRenderMeshesChanged>(rhino_event_kind.custom_render_meshes_changed,
            static raised => from document in raised.Document select new CustomRenderMeshesChanged(document, raised.Object, (RenderMeshChange)raised.Value)),
        EventRow.Of<ObjectEvent, TextureMappingChanged>(rhino_event_kind.object_texture_mapping_changed,
            static raised => from document in raised.Document select new TextureMappingChanged(document, raised.Id, raised.Object)),
        EventRow.Of<ObjectEvent, DecalChanged>(rhino_event_kind.decal_changed,
            static raised => from owner in raised.Object select new DecalChanged(owner, Conversions.Present(raised.Value), Conversions.Present(raised.Previous))));
}

public sealed record LayerDeletion(RhinoDoc Document, Seq<Layer> Layers, bool Quiet);

public sealed record TransformedObjects(
    Transform Transform, bool ObjectsWillBeCopied, Seq<Guid> ObjectIds, Seq<Guid> GripOwnerIds, int GripCount, Option<uint> Document) {
    public static TransformedObjects Of(RhinoTransformObjectsEventArgs args) {
        Seq<RhinoObject> objects = Conversions.Rows(args.Objects);
        Seq<RhinoObject> owners = Conversions.Rows(args.GripOwners);
        return new(
            args.Transform, args.ObjectsWillBeCopied, objects.Map(static item => item.Id).Strict(), owners.Map(static item => item.Id).Strict(), args.GripCount,
            (objects + owners).Choose(static item => Conversions.Serial(item.Document)).Head);
    }
}

public sealed record ContentTableChange(RenderContentKind Kind, RhinoDoc.RenderContentTableEventArgs Change);

public sealed record ObjectChange(
    Guid Id, ObjectChangeKind Kind, Option<string> Name, Option<BoundingBox> Before, Option<BoundingBox> After) {
    public Seq<BoundingBox> Bounds => (Before.ToSeq() + After.ToSeq()).Filter(static box => box.IsValid);
}

public sealed record DocumentChanges(HashMap<Guid, ObjectChange> Objects, SceneInvalidation Scene) {
    public static DocumentChanges Empty { get; } = new(HashMap<Guid, ObjectChange>(), SceneInvalidation.None);
    public bool IsEmpty => Objects.IsEmpty && !Global;
    public bool Global => Scene is not SceneInvalidation.None;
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
    IO<Unit> reset, IO<Unit> release) : IDisposable {
    public IO<DocumentChanges> Read { get; } = read;
    public HostEvent<DocumentChanges> Changed { get; } = changed;
    public IO<DocumentStamp> Stamp { get; } = stamp;
    public HostEvent<DocumentStamp> Stamped { get; } = stamped;
    public IO<Unit> Reset { get; } = reset;

    public void Dispose() => ignore(Session.Joined(release).IfFail(static error => Session.Failed(error, nameof(Dispose))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class DocumentEvents {

    private static readonly Seq<(rhino_rendering_info Setting, HostEvent<RenderPropertyChangedEvent> Changed)> s_renderPropertyEvents = [
        (rhino_rendering_info.render_channels, HostEvent.Of<RenderPropertyChangedEvent>(static h => RenderChannels.Changed += h, static h => RenderChannels.Changed -= h)),
        (rhino_rendering_info.safe_frame, HostEvent.Of<RenderPropertyChangedEvent>(static h => SafeFrame.Changed += h, static h => SafeFrame.Changed -= h)),
        (rhino_rendering_info.ground_plane, HostEvent.Of<RenderPropertyChangedEvent>(static h => GroundPlane.Changed += h, static h => GroundPlane.Changed -= h)),
        (rhino_rendering_info.skylight, HostEvent.Of<RenderPropertyChangedEvent>(static h => Skylight.Changed += h, static h => Skylight.Changed -= h)),
        (rhino_rendering_info.sun, HostEvent.Of<RenderPropertyChangedEvent>(static h => Sun.Changed += h, static h => Sun.Changed -= h)),
    ];

    private static readonly WatchedEvent<RhinoDoc> s_lightingSettingsChanged = new EventFamily<RhinoDoc>(
        nameof(RenderSettingsChanged), static doc => Some(doc.RuntimeSerialNumber),
        RenderSettingsChanged<RhinoDoc, RhinoDoc>(static (doc, _) => doc, rhino_rendering_info.sun, rhino_rendering_info.skylight, rhino_rendering_info.ground_plane))
        .Of<RhinoDoc>();

    // --- [DOCUMENTS]

    public static WatchedEvent<DocumentEventArgs> Created { get; } = Watched(nameof(Created),
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.NewDocument += h, h => watcher.NewDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentEventArgs> Closing { get; } = Watched(nameof(Closing),
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.CloseDocument += h, h => watcher.CloseDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opening { get; } = Watched(nameof(Opening),
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.BeginOpenDocument += h, h => watcher.BeginOpenDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opened { get; } = Watched(nameof(Opened),
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.EndOpenDocument += h, h => watcher.EndOpenDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentOpenEventArgs> ViewsReady { get; } =
        HostEvent.Of<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocumentInitialViewUpdate += h, static h => RhinoDoc.EndOpenDocumentInitialViewUpdate -= h)
            .Documented(DocumentSerial);

    public static DocumentEvent<DocumentSave> Saving { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.BeginSaveDocument += h, static h => RhinoDoc.BeginSaveDocument -= h)
            .Choose(DocumentSave.Of)
            .Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentSave> Saved { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.EndSaveDocument += h, static h => RhinoDoc.EndSaveDocument -= h)
            .Choose(DocumentSave.Of)
            .Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentEventArgs> Activated { get; } =
        HostEvent.Of<DocumentEventArgs>(static h => RhinoDoc.ActiveDocumentChanged += h, static h => RhinoDoc.ActiveDocumentChanged -= h)
            .Documented(DocumentSerial);

    public static DocumentEvent<DocumentEventArgs> PropertiesChanged { get; } =
        HostEvent.Of<DocumentEventArgs>(static h => RhinoDoc.DocumentPropertiesChanged += h, static h => RhinoDoc.DocumentPropertiesChanged -= h)
            .Documented(DocumentSerial);

    public static EventRow<TEvent>.Watched RenderSettingsChanged<TEvent, TChange>(
        Func<RhinoDoc, rhino_rendering_info, TChange> change, params Seq<rhino_rendering_info> settings)
        where TEvent : class where TChange : class, TEvent {
        bool Includes(rhino_rendering_info setting) => settings.IsEmpty || settings.Exists(held => held == setting);
        return EventRow.Of<TEvent, TChange>(rhino_event_kind.rendering_settings_changed, raised => {
            rhino_rendering_info setting = (rhino_rendering_info)raised.Value;
            return Includes(setting) ? raised.Document.Map(doc => change(doc, setting)) : None;
        }) with {
            Fallback = Some(Monoid.combine(s_renderPropertyEvents.Filter(row => Includes(row.Setting))
                .Map(row => row.Changed.Choose(args => Optional(args.Document).Map<TEvent>(doc => change(doc, row.Setting)))))),
        };
    }

    public static DocumentEvent<UnitsChangedWithScalingEventArgs> UnitsChanged { get; } =
        HostEvent.Of<UnitsChangedWithScalingEventArgs>(static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.UserStringChangedArgs> UserTextChanged { get; } =
        HostEvent.Of<RhinoDoc.UserStringChangedArgs>(static h => RhinoDoc.UserStringChanged += h, static h => RhinoDoc.UserStringChanged -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<RhinoDoc.WorksessionFileChangedEventArgs> WorksessionChanged { get; } =
        HostEvent.Of<RhinoDoc.WorksessionFileChangedEventArgs>(static h => RhinoDoc.WorksessionFileChanged += h, static h => RhinoDoc.WorksessionFileChanged -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<UndoRedoEventArgs> UndoRedone { get; } =
        HostEvent.Of<UndoRedoEventArgs>(static h => Command.UndoRedo += h, static h => Command.UndoRedo -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    // --- [OBJECTS]

    public static WatchedEvent<RhinoObjectEventArgs> ObjectAdded { get; } = Watched(nameof(ObjectAdded),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.AddRhinoObject += h, h => watcher.AddRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectDeleted { get; } = Watched(nameof(ObjectDeleted),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.DeleteRhinoObject += h, h => watcher.DeleteRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectUndeleted { get; } = Watched(nameof(ObjectUndeleted),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.UndeleteRhinoObject += h, h => watcher.UndeleteRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectPurged { get; } = Watched(nameof(ObjectPurged),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.PurgeRhinoObject += h, h => watcher.PurgeRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoReplaceObjectEventArgs> ObjectReplacing { get; } = Watched(nameof(ObjectReplacing),
        static watcher => HostEvent.Of<RhinoReplaceObjectEventArgs>(h => watcher.ReplaceRhinoObject += h, h => watcher.ReplaceRhinoObject -= h),
        static args => Conversions.Present(args.DocumentSerialNumber));

    public static WatchedEvent<ObjectEvent.Replaced> ObjectReplaced { get; } = ObjectEvent.Events.Of<ObjectEvent.Replaced>();

    public static WatchedEvent<ObjectEvent.MeshUpdated> ObjectMeshed { get; } = ObjectEvent.Events.Of<ObjectEvent.MeshUpdated>();

    public static WatchedEvent<ObjectEvent.DecalChanged> DecalsChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.DecalChanged>();

    public static WatchedEvent<ObjectEvent.UserDataTransformed> UserDataTransformed { get; } = ObjectEvent.Events.Of<ObjectEvent.UserDataTransformed>();

    public static WatchedEvent<ObjectEvent.CustomRenderMeshesChanged> RenderMeshesChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.CustomRenderMeshesChanged>();

    public static WatchedEvent<ObjectEvent.TextureMappingChanged> ObjectMappingChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.TextureMappingChanged>();

    public static DocumentEvent<RhinoTransformObjectsEventArgs> ObjectsTransforming { get; } =
        HostEvent.Of<RhinoTransformObjectsEventArgs>(static h => RhinoDoc.BeforeTransformObjects += h, static h => RhinoDoc.BeforeTransformObjects -= h).Documented(static args =>
            (Conversions.Rows(args.Objects) + Conversions.Rows(args.GripOwners)).Choose(static item => Conversions.Serial(item.Document)).Head);

    public static DocumentEvent<TransformedObjects> ObjectsTransformed { get; } = new(nameof(ObjectsTransformed),
        static deliver => Scopes.Attached(IO.lift(static () => new ConcurrentDictionary<uint, TransformedObjects>())
            .Bind(pending => ObjectsTransforming.Subscribe(args => pending[args.TransformEventId] = TransformedObjects.Of(args))
                >> HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static h => RhinoDoc.AfterTransformObjects += h, static h => RhinoDoc.AfterTransformObjects -= h)
                    .Choose(after => pending.TryRemove(after.TransformEventId, out TransformedObjects? moved) ? Some(moved) : Option<TransformedObjects>.None)
                    .Subscribe(deliver))),
        static moved => moved.Document);

    public static DocumentEvent<RhinoModifyObjectAttributesEventArgs> AttributesChanged { get; } =
        HostEvent.Of<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static WatchedEvent<ObjectEvent.SelectionChanged> SelectionChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.SelectionChanged>();

    public static DocumentEvent<RhinoObjectAnalysisModeChangedEventArgs> AnalysisModeChanged { get; } =
        HostEvent.Of<RhinoObjectAnalysisModeChangedEventArgs>(static h => RhinoObject.AnalysisModeChanged += h, static h => RhinoObject.AnalysisModeChanged -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.TextureMappingEventArgs> MappingChanged { get; } =
        HostEvent.Of<RhinoDoc.TextureMappingEventArgs>(static h => RhinoDoc.TextureMappingEvent += h, static h => RhinoDoc.TextureMappingEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    // --- [TABLES]

    public static DocumentEvent<LayerTableEventArgs> LayersChanged { get; } =
        HostEvent.Of<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<LinetypeTableEventArgs> LinetypesChanged { get; } =
        HostEvent.Of<LinetypeTableEventArgs>(static h => RhinoDoc.LinetypeTableEvent += h, static h => RhinoDoc.LinetypeTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<HatchPatternTableEventArgs> HatchPatternsChanged { get; } =
        HostEvent.Of<HatchPatternTableEventArgs>(static h => RhinoDoc.HatchPatternTableEvent += h, static h => RhinoDoc.HatchPatternTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<DimStyleTableEventArgs> DimensionStylesChanged { get; } =
        HostEvent.Of<DimStyleTableEventArgs>(static h => RhinoDoc.DimensionStyleTableEvent += h, static h => RhinoDoc.DimensionStyleTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<SectionStyleTableEventArgs> SectionStylesChanged { get; } =
        HostEvent.Of<SectionStyleTableEventArgs>(static h => RhinoDoc.SectionStyleTableEvent += h, static h => RhinoDoc.SectionStyleTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MaterialTableEventArgs> MaterialsChanged { get; } =
        HostEvent.Of<MaterialTableEventArgs>(static h => RhinoDoc.MaterialTableEvent += h, static h => RhinoDoc.MaterialTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<ContentTableChange> ContentsChanged { get; } =
        (Content(RenderContentKind.Material, static h => RhinoDoc.RenderMaterialsTableEvent += h, static h => RhinoDoc.RenderMaterialsTableEvent -= h)
            + Content(RenderContentKind.Environment, static h => RhinoDoc.RenderEnvironmentTableEvent += h, static h => RhinoDoc.RenderEnvironmentTableEvent -= h)
            + Content(RenderContentKind.Texture, static h => RhinoDoc.RenderTextureTableEvent += h, static h => RhinoDoc.RenderTextureTableEvent -= h))
        .Documented(static change => Conversions.Serial(change.Change.Document));

    private static HostEvent<ContentTableChange> Content(
        RenderContentKind kind, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> add, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> remove)
        => HostEvent.Of(add, remove, kind.ToString()).Choose(args => Some(new ContentTableChange(kind, args)));

    public static DocumentEvent<LightTableEventArgs> LightsChanged { get; } =
        HostEvent.Of<LightTableEventArgs>(static h => RhinoDoc.LightTableEvent += h, static h => RhinoDoc.LightTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<GroupTableEventArgs> GroupsChanged { get; } =
        HostEvent.Of<GroupTableEventArgs>(static h => RhinoDoc.GroupTableEvent += h, static h => RhinoDoc.GroupTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<InstanceDefinitionTableEventArgs> BlocksChanged { get; } =
        HostEvent.Of<InstanceDefinitionTableEventArgs>(static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupTableEventArgs> MarkupsChanged { get; } =
        HostEvent.Of<MarkupTableEventArgs>(static h => RhinoDoc.MarkupTableEvent += h, static h => RhinoDoc.MarkupTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupViewChangedEventArgs> MarkupViewChanged { get; } =
        HostEvent.Of<MarkupViewChangedEventArgs>(static h => RhinoDoc.MarkupViewChanged += h, static h => RhinoDoc.MarkupViewChanged -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<PageViewGroupTableEventArgs> PageGroupsChanged { get; } =
        HostEvent.Of<PageViewGroupTableEventArgs>(static h => RhinoDoc.PageViewGroupTableEvent += h, static h => RhinoDoc.PageViewGroupTableEvent -= h)
            .Documented(static args => Conversions.Serial(args.Document));

    public static HostQuestion<LayerDeletion, Seq<Layer>> LayerDeleting { get; } = new(nameof(LayerDeleting), static (headless, answer) =>
        EventWatches.Register(
            nameof(LayerDeleting),
            new rhino_watch { kinds = 1UL << (int)rhino_event_kind.delete_layer_check, headless = (rhino_headless_flags)headless, answers = true },
            raised => Answered(raised, answer)));

    // --- [CHANGES]

    public static IO<DocumentStamp> Stamp(RhinoDoc doc) => IO.lift(() => Captured(doc)).OnMainThread;

    public static DocumentChanges Diff(DocumentStamp prior, DocumentStamp current) => Difference(prior, current);

    public static IO<DocumentChanges> Diff(RhinoDoc doc, DocumentStamp prior) => Stamp(doc).Map(current => Diff(prior, current));

    public static IO<DocumentMark> Since(RhinoDoc doc)
        => (from opened in Stamp(doc)
            from marks in atomIO((Baseline: opened, Current: opened, Changes: DocumentChanges.Empty))
            from watched in Scopes.Owned(Touches(doc).PerTurn().Within(batch =>
                from present in marks.ValueIO
                let rescan = batch.Exists(static ids => ids.IsEmpty)
                let touched = batch.Flatten().Distinct().Strict()
                from current in IO.lift(() => rescan ? Captured(doc) : Revised(doc, present.Current, touched))
                from stored in marks.SwapIO(held => (held.Baseline, current, rescan
                    ? Diff(held.Baseline, current)
                    : Difference(held.Baseline, current, touched, held.Changes.Objects)))
                select unit, Delivery.Raised))
            let changed = HostEvent.Of(marks).Choose(static mark => Some(mark.Changes)).Distinct(static _ => unit, static changes => changes)
            let stamped = HostEvent.Of(marks).Choose(static mark => Some(mark.Current)).Distinct(static _ => unit, static stamp => stamp)
            let reset = from baseline in Stamp(doc)
                        from stored in marks.SwapIO(_ => (baseline, baseline, DocumentChanges.Empty))
                        select unit
            select new DocumentMark(marks.ValueIO.Map(static mark => mark.Changes), changed, marks.ValueIO.Map(static mark => mark.Current), stamped,
                reset.OnMainThread, watched.Release.OnMainThread)).OnMainThread;

    private static HostEvent<Seq<Guid>> Touches(RhinoDoc doc) {
        HostEvent<RhinoObjectEventArgs> lifecycle = ObjectAdded.WithHeadless().In(doc) + ObjectUndeleted.WithHeadless().In(doc)
            + ObjectDeleted.WithHeadless().In(doc) + ObjectPurged.WithHeadless().In(doc);
        HostEvent<Seq<Guid>> local = lifecycle.Choose(static args => Some(Touched(args.TheObject, args.ObjectId)))
            + ObjectReplacing.WithHeadless().In(doc).Choose(static args => Some(Touched(args.NewRhinoObject, args.ObjectId)))
            + ObjectReplaced.WithHeadless().In(doc).Choose(static args => {
                Seq<Guid> added = Touched(args.Added, args.Added.Id);
                return Some(added.IsEmpty || args.Deleted.Exists(static previous => Touched(previous, previous.Id).IsEmpty)
                    ? Seq<Guid>() : added + args.Deleted.Map(static previous => previous.Id).ToSeq());
            })
            + ObjectsTransformed.In(doc).Choose(args => {
                Seq<Guid> ids = args.ObjectIds + args.GripOwnerIds;
                return Some(ids.Exists(id => Touched(doc.Objects.FindId(id), id).IsEmpty) ? Seq<Guid>() : ids);
            })
            + AttributesChanged.In(doc).Choose(static args => Some(Touched(args.RhinoObject, args.RhinoObject.Id)))
            + ObjectMeshed.WithHeadless().In(doc).Choose(static args => Some(Touched(args.Owner, args.Owner.Id)))
            + UserDataTransformed.WithHeadless().In(doc).Choose(static args => Some(Touched(args.Owner, args.Owner.Id)))
            + DecalsChanged.WithHeadless().In(doc).Choose(static args => Some(Touched(args.Owner, args.Owner.Id)))
            + ObjectMappingChanged.WithHeadless().In(doc).Choose(static args => Some(args.Owner.Map(static owner => Touched(owner, owner.Id)).IfNone([])))
            + RenderMeshesChanged.WithHeadless().In(doc).Choose(static args => Some(args.Owner.Map(static owner => Touched(owner, owner.Id)).IfNone([])));
        HostEvent<Unit> global = LayersChanged.In(doc).Signal() + MaterialsChanged.In(doc).Signal() + BlocksChanged.In(doc).Signal()
            + LightsChanged.In(doc).Signal() + ContentsChanged.In(doc).Signal() + PropertiesChanged.In(doc).Signal() + MappingChanged.In(doc).Signal()
            + UndoRedone.In(doc).Signal() + WorksessionChanged.In(doc).Signal()
            + s_lightingSettingsChanged.WithHeadless().In(doc).Signal()
            + HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit))
            + HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
                .Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit));
        return local + global.Choose(static _ => Some(Seq<Guid>()));
    }

    private static Seq<Guid> Touched(RhinoObject? item, Guid id) => item is LightObject or { IsInstanceDefinitionGeometry: true } ? [] : Seq(id);

    private static DocumentStamp Captured(RhinoDoc doc) {
        HashMap<SceneInvalidation, uint> scene = Scene(doc);
        Func<RhinoObject, uint> member = memo<RhinoObject, uint>(Appearance);
        return new DocumentStamp(toHashMap(Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        })).Filter(Visible).Map(item => (item.Id, Fingerprint(item, member)))),
            toSeq(scene.Keys.Order()).Fold(0u, (crc, kind) => RhinoMath.CRC32(crc, unchecked((int)scene[kind])))) {
            Scene = scene,
        };
    }

    private static DocumentStamp Revised(RhinoDoc doc, DocumentStamp current, Seq<Guid> ids) {
        Func<RhinoObject, uint> member = memo<RhinoObject, uint>(Appearance);
        return current with {
            Objects = ids.Fold(current.Objects, (objects, id) => Optional(doc.Objects.FindId(id)).Filter(Visible)
                .Map(item => objects.AddOrUpdate(id, Fingerprint(item, member))).IfNone(() => objects.Remove(id))),
        };
    }

    private static bool Visible(RhinoObject item) => item is { IsDeleted: false, Visible: true, IsInstanceDefinitionGeometry: false } and not LightObject;

    private static ObjectFingerprint Fingerprint(RhinoObject item, Func<RhinoObject, uint> member) {
        (uint crc, BoundingBox bounds) = Placed(item, member, Transform.Identity, HashSet<Guid>());
        return new(crc, Conversions.Present(item.Name), bounds);
    }

    private static (uint Crc, BoundingBox Bounds) Placed(RhinoObject item, Func<RhinoObject, uint> member, Transform placement, HashSet<Guid> visited) {
        uint crc = member(item);
        if (item is not InstanceObject { InstanceDefinition: { } definition } instance || visited.Contains(definition.Id))
            return (crc, placement.IsIdentity ? item.Geometry.GetBoundingBox(accurate: false) : item.Geometry.GetBoundingBox(placement));

        Transform world = placement * instance.InstanceXform;
        HashSet<Guid> ancestors = visited.Add(definition.Id);
        return toSeq(Conversions.Rows(definition.GetObjects()).OrderBy(static child => child.Id))
            .Fold((Crc: crc, Bounds: BoundingBox.Empty), (held, child) => {
                (uint memberCrc, BoundingBox bounds) = Placed(child, member, world, ancestors);
                return (RhinoMath.CRC32(held.Crc, unchecked((int)memberCrc)), BoundingBox.Union(held.Bounds, bounds));
            });
    }

    private static uint Appearance(RhinoObject item) {
        Seq<bool> sides = [true, false];
        return sides.Fold(AttributesCrc(item, item.Geometry.DataCRC(0u)), (crc, front) => {
            using Material? material = item.GetMaterial(front);
            uint legacy = material?.DataCRC(crc) ?? crc;
            return Optional(item.GetRenderMaterial(front)).Fold(legacy, static (seed, paint) => RhinoMath.CRC32(seed, unchecked((int)paint.RenderHash)));
        });
    }

    private static uint AttributesCrc(RhinoObject item, uint seed) => RhinoMath.CRC32(seed, Encoding.UTF8.GetBytes(item.Attributes.ToJSON(new SerializationOptions())));

    private static HashMap<SceneInvalidation, uint> Scene(RhinoDoc doc) {
        using RenderSettings settings = doc.RenderSettings;
        using Sun sun = settings.Sun;
        using Skylight skylight = settings.Skylight;
        using GroundPlane ground = settings.GroundPlane;
        uint lighting = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Light), hash => hash
            .Integer(settings.AmbientLight.ToArgb()).Integer(Convert.ToInt32(settings.UseHiddenLights))
            .Rows(toSeq(Conversions.Rows(doc.Lights).Filter(static item => !item.IsDeleted).OrderBy(static item => item.Id)),
                static (held, item) => held.Id(item.Id).Integer(AttributesCrc(item, item.LightGeometry.DataCRC(0u))))));
        uint environment = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Environment), hash => hash
            .Integer((int)settings.BackgroundStyle).Integer(settings.BackgroundColorTop.ToArgb()).Integer(settings.BackgroundColorBottom.ToArgb())
            .Integer(Convert.ToInt32(settings.TransparentBackground)).Integer(Convert.ToInt32(settings.ScaleBackgroundToFit))
            .Rows(toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>()), (held, usage) => held.Integer((int)usage)
                .Id(settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering))
                .Integer(Optional(settings.RenderEnvironment(usage, RenderSettings.EnvironmentPurpose.ForRendering)).Map(static entry => entry.RenderHash).IfNone(0u)))));
        uint sky = RhinoMath.CRC32(RhinoMath.CRC32(0u, Convert.ToInt32(skylight.Enabled)), skylight.ShadowIntensity);
        uint floor = uint.CreateTruncating(ContentKeys.Of(nameof(SceneInvalidation.Ground), hash => hash
            .Integer(Convert.ToInt32(ground.Enabled)).Integer(Convert.ToInt32(ground.AutoAltitude)).Integer(Convert.ToInt32(ground.ShadowOnly))
            .Integer(Convert.ToInt32(ground.ShowUnderside)).Number(ground.Altitude)
            .Id(ground.MaterialInstanceId).Integer(Optional(doc.RenderMaterials.Find(ground.MaterialInstanceId)).Map(static material => material.RenderHash).IfNone(0u))
            .Number(ground.TextureOffset.X).Number(ground.TextureOffset.Y).Number(ground.TextureSize.X).Number(ground.TextureSize.Y).Number(ground.TextureRotation)));
        return toHashMap(Seq((SceneInvalidation.Light, lighting), (SceneInvalidation.Environment, environment),
            (SceneInvalidation.Sun, uint.CreateTruncating(sun.Hash)), (SceneInvalidation.Skylight, sky), (SceneInvalidation.Ground, floor)));
    }

    private static DocumentChanges Difference(DocumentStamp prior, DocumentStamp current, Seq<Guid> ids = default, HashMap<Guid, ObjectChange> existing = default) {
        Seq<Guid> touched = ids.IsEmpty ? (toSeq(prior.Objects.Keys) + toSeq(current.Objects.Keys)).Distinct().Strict() : ids;
        HashMap<Guid, ObjectChange> changes = touched.Fold(existing, (held, id) => Change(id, prior.Objects.Find(id), current.Objects.Find(id))
            .Map(change => held.AddOrUpdate(id, change)).IfNone(() => held.Remove(id)));
        SceneInvalidation scene = prior.SceneCrc == current.SceneCrc ? SceneInvalidation.None : prior.Scene.IsEmpty
            ? SceneInvalidation.Light | SceneInvalidation.Environment | SceneInvalidation.Sun | SceneInvalidation.Skylight | SceneInvalidation.Ground
            : current.Scene.Filter((kind, crc) => prior.Scene.Find(kind) != Some(crc)).Keys.Aggregate(SceneInvalidation.None, static (flags, kind) => flags | kind);
        return new DocumentChanges(changes, scene);
    }

    private static Option<ObjectChange> Change(Guid id, Option<ObjectFingerprint> before, Option<ObjectFingerprint> after)
        => (before.IsSome, after.IsSome, before == after) switch {
            (_, _, true) => None,
            (false, true, false) => Changed(id, ObjectChangeKind.Added, before, after),
            (true, false, false) => Changed(id, ObjectChangeKind.Removed, before, after),
            (true, true, false) => Changed(id, (from old in before from now in after where old.Bounds.Center != now.Bounds.Center select now).IsSome
                ? ObjectChangeKind.Moved : ObjectChangeKind.Modified, before, after),
            (false, false, false) => None,
        };

    private static Option<ObjectChange> Changed(Guid id, ObjectChangeKind kind, Option<ObjectFingerprint> before, Option<ObjectFingerprint> after)
        => new ObjectChange(id, kind, (after || before).Bind(static held => held.Name), before.Map(static held => held.Bounds), after.Map(static held => held.Bounds));

    // --- [FOLLOWING]

    public static IO<Unit> Each(Func<RhinoDoc, IO<Unit>> follow, HeadlessSources headless = HeadlessSources.Application)
        => when(IO.lift(() => headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless), Scopes.Attached(
            from scope in IO.env
            from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
            let followed = fun((uint serial) => Scopes.Replace(follows, serial,
                IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)).Bind(follow)).Scoped(scope))
            from post in MainLoop.Mailbox<uint, IO<Unit>>(static changes => Calls.Each(toSeq(changes.Values)).Map(unit))
            from arrived in (Created.WithHeadless(headless).Marks()
                    + Opened.WithHeadless(headless).Choose(static args => !args.Merge && !args.Reference ? DocumentSerial(args) : None))
                .Within(serial => post(serial, followed(serial)))
            from closed in Closing.WithHeadless(headless).Marks().Within(serial => post(serial, Scopes.Clear(follows, serial).Scoped(scope)))
            from present in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: headless.HasFlag(HeadlessSources.Documents))))
            from started in Calls.Each(present.Map(doc => followed(doc.RuntimeSerialNumber)))
            select unit)).As().OnMainThread;

    // --- [SOURCES]

    private static WatchedEvent<TArgs> Watched<TArgs>(string label, Func<EventWatcher, HostEvent<TArgs>> watch, Func<TArgs, Option<uint>> document)
        => new(label, (sources, deliver) => when(
                IO.lift(() => !RhinoApp.IsRunningHeadless || sources.HasFlag(HeadlessSources.Application)),
                Scopes.Attached(use(() => new EventWatcher(includeHeadlessDocuments: sources.HasFlag(HeadlessSources.Documents)))
                    .Bind(watcher => watch(watcher).Subscribe(deliver)))).As(),
            document);

    private static Option<uint> DocumentSerial(DocumentEventArgs args) => Conversions.Present(args.DocumentSerialNumber);

    private static Option<uint> ObjectSerial(RhinoObjectEventArgs args) => Conversions.Serial(args.TheObject?.Document);

    private static rhino_status Answered(rhino_event* raised, Func<LayerDeletion, Seq<Layer>> answer) {
        Span<int> layers = new(raised->layers, checked((int)raised->layer_count));
        Seq<int> asked = [.. layers];
        Optional(RhinoDoc.FromRuntimeSerialNumber(raised->document))
            .Map(document => {
                Seq<Option<Layer>> rows = asked.Map(index => Optional(document.Layers.FindIndex(index))).Strict();
                HashSet<Guid> kept = toHashSet(answer(new LayerDeletion(document, rows.Choose(identity).Strict(), raised->flag)).Map(static layer => layer.Id));
                return rows.Map(row => row.Filter(layer => kept.Contains(layer.Id)).Map(static layer => layer.Index).IfNone(-1)).Strict();
            })
            .IfNone(() => asked.Map(static _ => -1).Strict())
            .AsSpan()
            .CopyTo(layers);
        return rhino_status.done;
    }
}
