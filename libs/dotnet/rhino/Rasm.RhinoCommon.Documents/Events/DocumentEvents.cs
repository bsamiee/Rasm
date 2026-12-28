using System.Collections.Concurrent;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderMeshChange {
    SingleObject = (int)rhino_render_mesh_change.single_object,
    WholeDocument = (int)rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (int)rhino_render_mesh_change.document_render_meshes,
}

public sealed record ObjectRevision(Guid Id, uint RuntimeSerialNumber) {
    public IO<Option<RhinoObject>> Resolve => IO.lift(() => RaisedEvent.Found(RuntimeSerialNumber)).OnMainThread;

    internal static ObjectRevision Of(RhinoObject owner) => new(owner.Id, owner.RuntimeSerialNumber);
}

public closed record ObjectEvent {
    public sealed record MeshUpdated(RhinoObject Owner, MeshType Mesh) : ObjectEvent;

    public sealed record Replaced(uint DocumentSerial, ObjectRevision Deleted, ObjectRevision Added) : ObjectEvent;

    public sealed record SelectionChanged(uint DocumentSerial, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, Option<int> ClearedCount) : ObjectEvent {
        public bool Cleared => ClearedCount.IsSome;
    }

    public sealed record UserDataTransformed(RhinoObject Owner) : ObjectEvent;

    public sealed record CustomRenderMeshesChanged(RhinoDoc Document, Option<RhinoObject> Owner, RenderMeshChange Change) : ObjectEvent;

    public sealed record TextureMappingChanged(RhinoDoc Document, Guid Id, Option<RhinoObject> Owner) : ObjectEvent;

    public sealed record DecalChanged(RhinoObject Owner, Option<uint> Crc, Option<uint> Previous) : ObjectEvent;

    private static readonly HostEvent<ObjectEvent> s_replaced = new(nameof(Replaced), deliver => Scopes.Attached(
        from pending in IO.lift(static () => new ConcurrentDictionary<(uint Document, uint Serial), Replaced>())
        from before in DocumentEvents.ObjectReplacing.WithHeadless().Choose(static args =>
            from deleted in Optional(args.OldRhinoObject)
            from added in Optional(args.NewRhinoObject)
            select new Replaced(args.DocumentSerialNumber, ObjectRevision.Of(deleted), ObjectRevision.Of(added)))
            .Subscribe(raised => pending[(raised.DocumentSerial, raised.Added.RuntimeSerialNumber)] = raised)
        from after in (DocumentEvents.ObjectAdded.WithHeadless() + DocumentEvents.ObjectUndeleted.WithHeadless())
            .Choose(args => from added in Optional(args.TheObject)
                            from serial in Conversions.Serial(added.Document)
                            from replaced in pending.TryRemove((serial, added.RuntimeSerialNumber), out Replaced? matched) ? Some<ObjectEvent>(matched) : None
                            select replaced)
            .Subscribe(deliver)
        from idle in MainLoop.Idle.Choose(_ => Conversions.Present(!pending.IsEmpty, unit)).Subscribe(_ => pending.Clear())
        select unit));

    public static EventFamily<ObjectEvent> Events { get; } = new(nameof(ObjectEvent),
        static change => change switch {
            MeshUpdated { Owner: var owner } => Conversions.Serial(owner.Document),
            Replaced { DocumentSerial: var serial } => Conversions.Present(serial),
            SelectionChanged { DocumentSerial: var serial } => Conversions.Present(serial),
            UserDataTransformed { Owner: var owner } => Conversions.Serial(owner.Document),
            CustomRenderMeshesChanged { Document: var document } => Conversions.Serial(document),
            TextureMappingChanged { Document: var document } => Conversions.Serial(document),
            DecalChanged { Owner: var owner } => Conversions.Serial(owner.Document),
        },
        EventRow.Of<ObjectEvent, MeshUpdated>(rhino_event_kind.update_object_mesh,
            static raised => from owner in raised.Object select new MeshUpdated(owner, (MeshType)raised.Value)),
        EventRow.Of<ObjectEvent, Replaced>(rhino_event_kind.object_replaced,
            static raised => Some(new Replaced(raised.DocumentSerial,
                new ObjectRevision(raised.Ids.Head.IfNone(Guid.Empty), raised.Previous), new ObjectRevision(raised.Id, raised.ObjectSerial)))) with { Fallback = Some(s_replaced) },
        EventRow.Of<ObjectEvent, SelectionChanged>(rhino_event_kind.change_object_select_state,
            static raised => from serial in Conversions.Present(raised.DocumentSerial)
                             let changes = raised.Ids.Zip(raised.Numbers, static (id, revision) => new ObjectRevision(id, revision)).Strict()
                             where !changes.IsEmpty
                             select new SelectionChanged(serial, changes.Take(raised.Split).Strict(), changes.Skip(raised.Split).Strict(), None)) with {
            Fallback = Some((HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                        + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                    .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial =>
                        (args.Selected, Objects: Conversions.Rows(args.RhinoObjects).Map(ObjectRevision.Of).Strict()) switch {
                            (true, var objects) => new SelectionChanged(serial, objects, [], None),
                            (false, var objects) => new SelectionChanged(serial, [], objects, None),
                        }))),
        },
        EventRow.Of<ObjectEvent, SelectionChanged>(rhino_event_kind.clear_object_selection,
            static raised => Conversions.Present(raised.DocumentSerial).Map(serial => new SelectionChanged(serial, [], [], Some(raised.Index)))) with {
            Fallback = Some(HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial => new SelectionChanged(serial, [], [], Some(args.ObjectCount))))),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe partial class DocumentEvents {
    private sealed class SharedWatcher(bool includeHeadlessDocuments) {
        private readonly Lock _gate = new();
        private (EventWatcher? Watcher, int Count) _subscription;

        internal IO<EventWatcher> Acquire => Scopes.Acquired(IO.lift(Open).OnMainThread, _ => IO.lift(Close).OnMainThread);

        private EventWatcher Open() {
            lock (_gate) {
                EventWatcher watcher = _subscription.Watcher ?? new EventWatcher(includeHeadlessDocuments);
                _subscription = (watcher, _subscription.Count + 1);
                return watcher;
            }
        }

        private void Close() => Retire()?.Dispose();

        private EventWatcher? Retire() {
            lock (_gate) {
                ((EventWatcher? Watcher, int Count) Remaining, EventWatcher? Retired) transition = _subscription switch {
                    (var watcher, <= 1) => (default, watcher),
                    (var watcher, var count) => ((watcher, count - 1), null),
                };
                _subscription = transition.Remaining;
                return transition.Retired;
            }
        }
    }

    private static readonly Seq<(rhino_rendering_info Setting, HostEvent<RenderPropertyChangedEvent> Changed)> s_renderPropertyEvents = [
        (rhino_rendering_info.render_channels, HostEvent.Of<RenderPropertyChangedEvent>(static h => RenderChannels.Changed += h, static h => RenderChannels.Changed -= h)),
        (rhino_rendering_info.safe_frame, HostEvent.Of<RenderPropertyChangedEvent>(static h => SafeFrame.Changed += h, static h => SafeFrame.Changed -= h)),
        (rhino_rendering_info.ground_plane, HostEvent.Of<RenderPropertyChangedEvent>(static h => GroundPlane.Changed += h, static h => GroundPlane.Changed -= h)),
        (rhino_rendering_info.skylight, HostEvent.Of<RenderPropertyChangedEvent>(static h => Skylight.Changed += h, static h => Skylight.Changed -= h)),
        (rhino_rendering_info.sun, HostEvent.Of<RenderPropertyChangedEvent>(static h => Sun.Changed += h, static h => Sun.Changed -= h)),
    ];

    private static readonly SharedWatcher s_visibleWatcher = new(includeHeadlessDocuments: false);
    private static readonly SharedWatcher s_allDocumentsWatcher = new(includeHeadlessDocuments: true);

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

    public static IO<Unit> Each(Func<RhinoDoc, IO<Unit>> follow, HeadlessSources headless = HeadlessSources.Application, bool coalesce = true)
        => when(IO.lift(() => headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless), Scopes.Attached(
            from scope in IO.env
            from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
            let followed = fun((uint serial) => Scopes.Replace(follows, serial,
                IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)).Bind(follow)).Scoped(scope))
            from post in coalesce switch {
                true => MainLoop.Mailbox<uint, IO<Unit>>(static changes => Calls.Each(toSeq(changes.Values)).Map(unit)),
                false => IO.pure(fun(static (uint _, IO<Unit> work) => work)),
            }
            from arrived in (Created.WithHeadless(headless).Marks()
                    + Opened.WithHeadless(headless).Choose(static args => !args.Merge && !args.Reference ? DocumentSerial(args) : None))
                .Within(serial => post(serial, followed(serial)))
            from closed in Closing.WithHeadless(headless).Marks().Within(serial => post(serial, Scopes.Clear(follows, serial).Scoped(scope)))
            from present in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: headless.HasFlag(HeadlessSources.Documents))))
            from started in Calls.Each(present.Map(doc => followed(doc.RuntimeSerialNumber)))
            select unit)).As().OnMainThread;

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
                    .Subscribe(deliver)
                >> (Closing.WithHeadless().Marks() + UndoRedone.Marks()).Subscribe(serial => EvictTransforms(pending, serial)))),
        static moved => moved.Document);

    private static void EvictTransforms(ConcurrentDictionary<uint, TransformedObjects> pending, uint serial)
        => toSeq(pending).Filter(entry => entry.Value.Document == Some(serial)).Iter(entry => ignore(pending.TryRemove(entry)));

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
            new rhino_watch { kinds = 1UL << (int)rhino_event_kind.delete_layer_check, headless = (rhino_headless_flags)headless, delivery = rhino_event_delivery.main_thread },
            raised => Answered(raised, answer)));

    // --- [SOURCES]

    private static WatchedEvent<TArgs> Watched<TArgs>(string label, Func<EventWatcher, HostEvent<TArgs>> watch, Func<TArgs, Option<uint>> document)
        => new(label, (sources, deliver) => when(
                IO.lift(() => !RhinoApp.IsRunningHeadless || sources.HasFlag(HeadlessSources.Application)),
                Scopes.Attached((sources.HasFlag(HeadlessSources.Documents) ? s_allDocumentsWatcher : s_visibleWatcher)
                    .Acquire.Bind(watcher => watch(watcher).Subscribe(deliver)))).As(),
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
