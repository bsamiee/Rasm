using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderMeshChange : uint {
    SingleObject = (uint)rasm_rhino_render_mesh_change.single_object,
    WholeDocument = (uint)rasm_rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (uint)rasm_rhino_render_mesh_change.document_render_meshes,
}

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
        EventRow<ObjectEvent>.Of<MeshUpdated>(rasm_rhino_event_kind.update_object_mesh,
            static raised => from owner in raised.Object select new MeshUpdated(owner, (MeshType)raised.Value)),
        EventRow<ObjectEvent>.Of<Replaced>(rasm_rhino_event_kind.object_replaced,
            static raised => from added in raised.Object select new Replaced(RaisedEvent.Found(raised.Previous), added)),
        EventRow<ObjectEvent>.Of<SelectionChanged>(rasm_rhino_event_kind.change_object_select_state,
            static raised => from document in raised.Document
                             let selected = raised.Numbers.Take(raised.Split).Choose(RaisedEvent.Found).Strict()
                             let deselected = raised.Numbers.Skip(raised.Split).Choose(RaisedEvent.Found).Strict()
                             where !(selected.IsEmpty && deselected.IsEmpty)
                             select new SelectionChanged(document, selected, deselected, Cleared: false)),
        EventRow<ObjectEvent>.Of<UserDataTransformed>(rasm_rhino_event_kind.user_data_transformed,
            static raised => from owner in raised.Object select new UserDataTransformed(owner)),
        EventRow<ObjectEvent>.Of<CustomRenderMeshesChanged>(rasm_rhino_event_kind.custom_render_meshes_changed,
            static raised => from document in raised.Document select new CustomRenderMeshesChanged(document, raised.Object, (RenderMeshChange)raised.Value)),
        EventRow<ObjectEvent>.Of<TextureMappingChanged>(rasm_rhino_event_kind.object_texture_mapping_changed,
            static raised => from document in raised.Document select new TextureMappingChanged(document, raised.Id, raised.Object)),
        EventRow<ObjectEvent>.Of<DecalChanged>(rasm_rhino_event_kind.decal_changed,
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
            (objects.Head || owners.Head).Bind(static item => Conversions.Serial(item.Document)));
    }
}

public sealed record ContentTableChange(RenderContentKind Kind, RhinoDoc.RenderContentTableEventArgs Change);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class DocumentEvents {

    // --- [DOCUMENTS]

    public static WatchedEvent<DocumentEventArgs> Created { get; } = Watched<DocumentEventArgs>(nameof(Created),
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.NewDocument += h, h => watcher.NewDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentEventArgs> Closing { get; } = Watched<DocumentEventArgs>(nameof(Closing),
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.CloseDocument += h, h => watcher.CloseDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opening { get; } = Watched<DocumentOpenEventArgs>(nameof(Opening),
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.BeginOpenDocument += h, h => watcher.BeginOpenDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opened { get; } = Watched<DocumentOpenEventArgs>(nameof(Opened),
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.EndOpenDocument += h, h => watcher.EndOpenDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentOpenEventArgs> ViewsReady { get; } =
        HostEvent.Of<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocumentInitialViewUpdate += h, static h => RhinoDoc.EndOpenDocumentInitialViewUpdate -= h).Documented(DocumentSerial);

    public static DocumentEvent<DocumentSave> Saving { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.BeginSaveDocument += h, static h => RhinoDoc.BeginSaveDocument -= h).Choose(DocumentSave.Of).Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentSave> Saved { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.EndSaveDocument += h, static h => RhinoDoc.EndSaveDocument -= h).Choose(DocumentSave.Of).Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentEventArgs> Activated { get; } = HostEvent.Of<DocumentEventArgs>(static h => RhinoDoc.ActiveDocumentChanged += h, static h => RhinoDoc.ActiveDocumentChanged -= h).Documented(DocumentSerial);

    public static DocumentEvent<DocumentEventArgs> PropertiesChanged { get; } = HostEvent.Of<DocumentEventArgs>(static h => RhinoDoc.DocumentPropertiesChanged += h, static h => RhinoDoc.DocumentPropertiesChanged -= h).Documented(DocumentSerial);

    public static DocumentEvent<UnitsChangedWithScalingEventArgs> UnitsChanged { get; } =
        HostEvent.Of<UnitsChangedWithScalingEventArgs>(static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h).Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.UserStringChangedArgs> UserTextChanged { get; } =
        HostEvent.Of<RhinoDoc.UserStringChangedArgs>(static h => RhinoDoc.UserStringChanged += h, static h => RhinoDoc.UserStringChanged -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<RhinoDoc.WorksessionFileChangedEventArgs> WorksessionChanged { get; } =
        HostEvent.Of<RhinoDoc.WorksessionFileChangedEventArgs>(static h => RhinoDoc.WorksessionFileChanged += h, static h => RhinoDoc.WorksessionFileChanged -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<UndoRedoEventArgs> UndoRedone { get; } =
        HostEvent.Of<UndoRedoEventArgs>(static h => Command.UndoRedo += h, static h => Command.UndoRedo -= h).Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    // --- [OBJECTS]

    public static WatchedEvent<RhinoObjectEventArgs> ObjectAdded { get; } = Watched<RhinoObjectEventArgs>(nameof(ObjectAdded),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.AddRhinoObject += h, h => watcher.AddRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectDeleted { get; } = Watched<RhinoObjectEventArgs>(nameof(ObjectDeleted),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.DeleteRhinoObject += h, h => watcher.DeleteRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectRestored { get; } = Watched<RhinoObjectEventArgs>(nameof(ObjectRestored),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.UndeleteRhinoObject += h, h => watcher.UndeleteRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoObjectEventArgs> ObjectPurged { get; } = Watched<RhinoObjectEventArgs>(nameof(ObjectPurged),
        static watcher => HostEvent.Of<RhinoObjectEventArgs>(h => watcher.PurgeRhinoObject += h, h => watcher.PurgeRhinoObject -= h), ObjectSerial);

    public static WatchedEvent<RhinoReplaceObjectEventArgs> ObjectReplacing { get; } = Watched<RhinoReplaceObjectEventArgs>(nameof(ObjectReplacing),
        static watcher => HostEvent.Of<RhinoReplaceObjectEventArgs>(h => watcher.ReplaceRhinoObject += h, h => watcher.ReplaceRhinoObject -= h),
        static args => Conversions.Present(args.DocumentSerialNumber));

    public static WatchedEvent<ObjectEvent.Replaced> ObjectReplaced { get; } = ObjectEvent.Events.Of<ObjectEvent.Replaced>();

    public static WatchedEvent<ObjectEvent.MeshUpdated> ObjectMeshed { get; } = ObjectEvent.Events.Of<ObjectEvent.MeshUpdated>();

    public static WatchedEvent<ObjectEvent.DecalChanged> DecalsChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.DecalChanged>();

    public static WatchedEvent<ObjectEvent.UserDataTransformed> UserDataTransformed { get; } = ObjectEvent.Events.Of<ObjectEvent.UserDataTransformed>();

    public static WatchedEvent<ObjectEvent.CustomRenderMeshesChanged> RenderMeshesChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.CustomRenderMeshesChanged>();

    public static WatchedEvent<ObjectEvent.TextureMappingChanged> ObjectMappingChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.TextureMappingChanged>();

    public static DocumentEvent<RhinoTransformObjectsEventArgs> ObjectsTransforming { get; } =
        HostEvent.Of<RhinoTransformObjectsEventArgs>(static h => RhinoDoc.BeforeTransformObjects += h, static h => RhinoDoc.BeforeTransformObjects -= h).Documented(static args => TransformedObjects.Of(args).Document);

    public static DocumentEvent<TransformedObjects> ObjectsTransformed { get; } = new(nameof(ObjectsTransformed),
        static deliver => IO.lift(static () => Atom((Pending: HashMap<uint, TransformedObjects>(), Taken: Option<TransformedObjects>.None)))
            .Bind(pending => ObjectsTransforming.Choose(static args => Some((Id: args.TransformEventId, Moved: TransformedObjects.Of(args))))
                    .Subscribe(before => ignore(pending.Swap(held => (held.Pending.AddOrUpdate(before.Id, before.Moved), None))))
                >> HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static h => RhinoDoc.AfterTransformObjects += h, static h => RhinoDoc.AfterTransformObjects -= h)
                    .Choose(after => pending.Swap(held => (held.Pending.Remove(after.TransformEventId), held.Pending.Find(after.TransformEventId))).Taken)
                    .Subscribe(deliver)),
        static moved => moved.Document);

    public static DocumentEvent<RhinoModifyObjectAttributesEventArgs> AttributesChanged { get; } =
        HostEvent.Of<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h).Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<ObjectEvent.SelectionChanged> SelectionChanged { get; } = new(nameof(SelectionChanged),
        static deliver => iff(
            IO.lift(static () => Native.Available),
            ObjectEvent.Events.Of<ObjectEvent.SelectionChanged>().Subscribe(deliver),
            (HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h) + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                .Choose(static args => Optional(args.Document).Map(document => (args.Selected, Objects: Conversions.Rows(args.RhinoObjects)) switch {
                    (true, var objects) => new ObjectEvent.SelectionChanged(document, objects, [], Cleared: false),
                    (false, var objects) => new ObjectEvent.SelectionChanged(document, [], objects, Cleared: false),
                }))
                .Combine(HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                    .Choose(static args => Optional(args.Document).Map(static document => new ObjectEvent.SelectionChanged(document, [], [], Cleared: true))))
                .Subscribe(deliver)).As(),
        static change => Conversions.Serial(change.Document));

    public static DocumentEvent<RhinoObjectAnalysisModeChangedEventArgs> AnalysisModeChanged { get; } =
        HostEvent.Of<RhinoObjectAnalysisModeChangedEventArgs>(static h => RhinoObject.AnalysisModeChanged += h, static h => RhinoObject.AnalysisModeChanged -= h).Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.TextureMappingEventArgs> MappingChanged { get; } =
        HostEvent.Of<RhinoDoc.TextureMappingEventArgs>(static h => RhinoDoc.TextureMappingEvent += h, static h => RhinoDoc.TextureMappingEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    // --- [TABLES]

    public static DocumentEvent<LayerTableEventArgs> LayersChanged { get; } = HostEvent.Of<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<LinetypeTableEventArgs> LinetypesChanged { get; } =
        HostEvent.Of<LinetypeTableEventArgs>(static h => RhinoDoc.LinetypeTableEvent += h, static h => RhinoDoc.LinetypeTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<HatchPatternTableEventArgs> HatchPatternsChanged { get; } =
        HostEvent.Of<HatchPatternTableEventArgs>(static h => RhinoDoc.HatchPatternTableEvent += h, static h => RhinoDoc.HatchPatternTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<DimStyleTableEventArgs> DimensionStylesChanged { get; } =
        HostEvent.Of<DimStyleTableEventArgs>(static h => RhinoDoc.DimensionStyleTableEvent += h, static h => RhinoDoc.DimensionStyleTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<SectionStyleTableEventArgs> SectionStylesChanged { get; } =
        HostEvent.Of<SectionStyleTableEventArgs>(static h => RhinoDoc.SectionStyleTableEvent += h, static h => RhinoDoc.SectionStyleTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MaterialTableEventArgs> MaterialsChanged { get; } =
        HostEvent.Of<MaterialTableEventArgs>(static h => RhinoDoc.MaterialTableEvent += h, static h => RhinoDoc.MaterialTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<ContentTableChange> ContentsChanged { get; } =
        (HostEvent.Of<RhinoDoc.RenderContentTableEventArgs>(static h => RhinoDoc.RenderMaterialsTableEvent += h, static h => RhinoDoc.RenderMaterialsTableEvent -= h).Choose(static args => Some(new ContentTableChange(RenderContentKind.Material, args)))
            + HostEvent.Of<RhinoDoc.RenderContentTableEventArgs>(static h => RhinoDoc.RenderEnvironmentTableEvent += h, static h => RhinoDoc.RenderEnvironmentTableEvent -= h).Choose(static args => Some(new ContentTableChange(RenderContentKind.Environment, args)))
            + HostEvent.Of<RhinoDoc.RenderContentTableEventArgs>(static h => RhinoDoc.RenderTextureTableEvent += h, static h => RhinoDoc.RenderTextureTableEvent -= h).Choose(static args => Some(new ContentTableChange(RenderContentKind.Texture, args))))
        .Documented(static change => Conversions.Serial(change.Change.Document));

    public static DocumentEvent<LightTableEventArgs> LightsChanged { get; } = HostEvent.Of<LightTableEventArgs>(static h => RhinoDoc.LightTableEvent += h, static h => RhinoDoc.LightTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<GroupTableEventArgs> GroupsChanged { get; } = HostEvent.Of<GroupTableEventArgs>(static h => RhinoDoc.GroupTableEvent += h, static h => RhinoDoc.GroupTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<InstanceDefinitionTableEventArgs> BlocksChanged { get; } =
        HostEvent.Of<InstanceDefinitionTableEventArgs>(static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupTableEventArgs> MarkupsChanged { get; } =
        HostEvent.Of<MarkupTableEventArgs>(static h => RhinoDoc.MarkupTableEvent += h, static h => RhinoDoc.MarkupTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupViewChangedEventArgs> MarkupViewChanged { get; } =
        HostEvent.Of<MarkupViewChangedEventArgs>(static h => RhinoDoc.MarkupViewChanged += h, static h => RhinoDoc.MarkupViewChanged -= h).Documented(static args => Conversions.Serial(args.Document));

    public static DocumentEvent<PageViewGroupTableEventArgs> PageGroupsChanged { get; } =
        HostEvent.Of<PageViewGroupTableEventArgs>(static h => RhinoDoc.PageViewGroupTableEvent += h, static h => RhinoDoc.PageViewGroupTableEvent -= h).Documented(static args => Conversions.Serial(args.Document));

    public static HostQuestion<LayerDeletion, Seq<Layer>> LayerDeleting { get; } = new(nameof(LayerDeleting), static (headless, answer) =>
        EventWatches.Register(
            nameof(LayerDeleting),
            new rasm_rhino_watch { kinds = 1UL << (int)rasm_rhino_event_kind.delete_layer_check, headless = (rasm_rhino_headless_flags)headless, answers = true },
            raised => Answered(raised, answer)));

    // --- [FOLLOWING]

    public static IO<Unit> Each(Func<RhinoDoc, IO<Unit>> follow, HeadlessSources headless = HeadlessSources.Application)
        => from scope in IO.env
           from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
           let followed = fun((uint serial) =>
               Products.Replace(follows, serial, IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial))).Bind(follow)).Scoped(scope))
           from arrived in (Created.WithHeadless(headless).Choose(static args => Some(args.DocumentSerialNumber))
                   + Opened.WithHeadless(headless).Choose(static args => Conversions.Present(!args.Merge && !args.Reference, args.DocumentSerialNumber)))
               .Within(followed, Delivery.Started)
           from closed in Closing.WithHeadless(headless).Within(args => Products.Clear(follows, args.DocumentSerialNumber).Scoped(scope), Delivery.Started)
           from present in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: headless.HasFlag(HeadlessSources.Documents))))
           from started in Products.Each(present.Map(doc => followed(doc.RuntimeSerialNumber)))
           select unit;

    // --- [SOURCES]

    private static WatchedEvent<TArgs> Watched<TArgs>(string label, Func<EventWatcher, HostEvent<TArgs>> watch, Func<TArgs, Option<uint>> document)
        => new(label, (sources, deliver) =>
            use(() => new EventWatcher(includeHeadlessDocuments: sources.HasFlag(HeadlessSources.Documents)))
                .Bind(watcher => watch(watcher)
                    .Choose(args => Conversions.Present(!RhinoApp.IsRunningHeadless || sources.HasFlag(HeadlessSources.Application), args))
                    .Subscribe(deliver)),
            document);

    private static Option<uint> DocumentSerial(DocumentEventArgs args) => Conversions.Present(args.DocumentSerialNumber);

    private static Option<uint> ObjectSerial(RhinoObjectEventArgs args) => Conversions.Serial(args.TheObject?.Document);

    private static rasm_rhino_status Answered(rasm_rhino_event* raised, Func<LayerDeletion, Seq<Layer>> answer) {
        Span<int> layers = new(raised->layers, checked((int)raised->layer_count));
        Seq<int> asked = [.. layers];
        Optional(RhinoDoc.FromRuntimeSerialNumber(raised->document))
            .Map(document => toSet(answer(new LayerDeletion(document, asked.Choose(index => Optional(document.Layers.FindIndex(index))).Strict(), raised->flag))
                .Map(static layer => layer.Index)))
            .Map(kept => asked.Map(index => kept.Contains(index) ? index : -1).Strict())
            .IfNone(asked)
            .AsSpan()
            .CopyTo(layers);
        return rasm_rhino_status.done;
    }
}
