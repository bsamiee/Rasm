using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("An object with the geometry it has now. A replacement keeps the id and has another serial number")]
public sealed record ObjectRevision(Guid Id, uint RuntimeSerialNumber) {
    public IO<Option<RhinoObject>> Resolve => IO.lift(Find).OnMainThread;

    public Option<RhinoObject> Find() => Conversions.Present(RuntimeSerialNumber).Bind(static serial => Optional(RhinoObject.FromRuntimeSerialNumber(serial)));

    public static ObjectRevision Of(RhinoObject owner) => new(owner.Id, owner.RuntimeSerialNumber);
}

public sealed record ObjectTableChange(Option<uint> DocumentSerialNumber, ObjectRevision Revision, RhinoObject? TheObject) {
    public Guid ObjectId => Revision.Id;

    internal static ObjectTableChange Of(RhinoObjectEventArgs args) {
        RhinoObject? found = args.TheObject;
        return new(Conversions.Serial(found?.Document), new ObjectRevision(args.ObjectId, found?.RuntimeSerialNumber ?? 0u), found);
    }
}

public sealed record ObjectReplacement(uint DocumentSerialNumber, ObjectRevision Deleted, ObjectRevision Added) {
    internal StrongBox<RhinoReplaceObjectEventArgs?> Lent { private get; init; } = new();

    public Guid ObjectId => Deleted.Id;

    public RhinoObject? OldRhinoObject => Volatile.Read(ref Lent.Value) is { } args ? args.OldRhinoObject : RhinoObject.FromRuntimeSerialNumber(Deleted.RuntimeSerialNumber);

    [Description("Before the event ends the new object is reached here alone, as the document does not hold it yet")]
    public RhinoObject? NewRhinoObject => Volatile.Read(ref Lent.Value) is { } args ? args.NewRhinoObject : RhinoObject.FromRuntimeSerialNumber(Added.RuntimeSerialNumber);
}

public sealed class AttributesChange {
    private readonly StrongBox<RhinoModifyObjectAttributesEventArgs?> _lent;

    internal AttributesChange(RhinoModifyObjectAttributesEventArgs args, StrongBox<RhinoModifyObjectAttributesEventArgs?> lent)
        => (DocumentSerialNumber, RhinoObject, _lent) = (args.DocumentSerialNumber, args.RhinoObject, lent);

    public uint DocumentSerialNumber { get; }

    public RhinoObject RhinoObject { get; }

    public RhinoDoc? Document => RhinoDoc.FromRuntimeSerialNumber(DocumentSerialNumber);

    [Description("A copy of the attributes before the change, made at the first read. It is null when nothing read it while Rhino raised the event")]
    public ObjectAttributes? OldAttributes => field ??= Volatile.Read(ref _lent.Value)?.OldAttributes.Duplicate();

    public ObjectAttributes NewAttributes => RhinoObject.Attributes;
}

public sealed record TransformedObjects(
    uint TransformEventId, Transform Transform, bool ObjectsWillBeCopied, Seq<ObjectRevision> Objects, Seq<GripObject> Grips, Seq<ObjectRevision> GripOwners, Option<uint> DocumentSerialNumber) {
    internal static TransformedObjects Of(RhinoTransformObjectsEventArgs args) {
        Seq<RhinoObject> objects = Conversions.Rows(args.Objects);
        Seq<RhinoObject> owners = Conversions.Rows(args.GripOwners);
        return new(
            args.TransformEventId, args.Transform, args.ObjectsWillBeCopied, objects.Map(ObjectRevision.Of).Strict(), Conversions.Rows(args.Grips), owners.Map(ObjectRevision.Of).Strict(),
            (objects + owners).Choose(static item => Conversions.Serial(item.Document)).Head);
    }
}

public sealed record UndoChange(uint DocumentSerialNumber, UndoRedoEventArgs Change) {
    public bool Stepped => Change.IsEndUndo || Change.IsEndRedo;

    internal static Seq<UndoChange> Of(UndoRedoEventArgs args) {
        bool stepping = args.IsBeginUndo || args.IsEndUndo || args.IsBeginRedo || args.IsEndRedo;
        Seq<(uint Document, uint Record)> open = Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true))
            .Map(static doc => (doc.RuntimeSerialNumber, doc.CurrentUndoRecordSerialNumber)).Strict();
        Seq<(uint Document, uint Record)> recording = open.Filter(row => row.Record == args.UndoSerialNumber || (stepping && row.Record is not 0u)).Strict();
        return (recording.IsEmpty ? open : recording).Map(row => new UndoChange(row.Document, args)).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class DocumentEvents {
    private sealed class SharedWatcher(bool includeHeadlessDocuments) {
        private (EventWatcher? Watcher, int Readers) _shared;

        internal IO<EventWatcher> Acquire
            => Scopes.Acquired(IO.lift(Open).OnMainThread, _ => IO.lift(Retired).Bind(static last =>
                last.Traverse(static watcher => MainLoop.Post(IO.lift(watcher.Dispose).OnMainThread)).As().Map(unit)).OnMainThread);

        private EventWatcher Open() {
            EventWatcher watcher = _shared.Watcher ?? new EventWatcher(includeHeadlessDocuments);
            _shared = (watcher, _shared.Readers + 1);
            return watcher;
        }

        private Option<EventWatcher> Retired() {
            (EventWatcher? watcher, int readers) = _shared;
            _shared = readers > 1 ? (watcher, readers - 1) : default;
            return Optional(watcher).Filter(_ => readers is 1);
        }
    }

    private static readonly SharedWatcher s_visibleWatcher = new(includeHeadlessDocuments: false);
    private static readonly SharedWatcher s_allDocumentsWatcher = new(includeHeadlessDocuments: true);

    // --- [LIFETIME]

    extension(RhinoDoc) {
        public static Option<RhinoDoc> Live(uint serial)
            => serial is not 0u && RhinoDoc.FromRuntimeSerialNumber(serial) is { IsClosing: false } open ? Some(open) : None;
    }

    extension(RhinoDoc doc) {
        public bool IsLive => RhinoDoc.Live(doc.RuntimeSerialNumber).IsSome;

        public IO<Owned<T>> Follow<T>(IO<T> body)
            => from state in atomIO((Life: Option<Owned<T>>.None, Closed: false))
               from life in Scopes.Owned<T>(
                       from scope in IO.env
                       from closing in Closing.In(doc).Within(_ => state.SwapIO(static held => (held.Life, true))
                           .Bind(held => held.Life.Match(Some: static owned => owned.Release, None: () => IO.lift(scope.Source.Cancel))))
                       from open in IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Missing, doc.RuntimeSerialNumber)).OnMainThread
                       from value in body
                       select value)
                   | @catch(error => error.Is(Errors.Cancelled) && state.Value.Closed, _ => IO.fail<Owned<T>>(Ended(doc)))
               from kept in state.SwapIO(held => (Some(life), held.Closed)).Bind(held => held.Closed ? life.Release >> IO.fail<Unit>(Ended(doc)) : unitIO)
               select life;

        public IO<T> WhileOpen<T>(IO<T> work)
            => (from caller in IO.env
                from life in doc.Follow(unitIO)
                let closed = fun(() => life.Scope.Token.IsCancellationRequested && !caller.Token.IsCancellationRequested)
                from result in work.Bracket().Scoped(Some(life.Scope)) | @catch(error => error.Is(Errors.Cancelled) && closed(), _ => IO.fail<T>(Ended(doc)))
                from current in IO.lift(() => closed() ? Fin.Fail<T>(Ended(doc)) : result)
                select current).Bracket();
    }

    private static Fault<RhinoReason> Ended(RhinoDoc doc) => Fault.Of(RhinoReason.Unfinished, doc.RuntimeSerialNumber);

    public static HostEvent<Unit> ModelChanged(RhinoDoc doc)
        => DocumentMark.Touches(doc).Choose(static change => Conversions.Present(change.Rescan || !change.Objects.IsEmpty, unit)) + UnitsChanged.In(doc).Signal();

    public static IO<Unit> Each(Func<RhinoDoc, IO<Unit>> follow, HeadlessSources headless = HeadlessSources.Application, bool coalesce = true)
        => when(IO.lift(() => headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless), Scopes.Attached(
            from scope in IO.env
            from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
            let followed = fun((uint serial) => (IO.lift(() => RhinoDoc.Live(serial)).Bind(live => live.Traverse(doc =>
                Scopes.Replace(follows, serial, doc.Follow(follow(doc)).Map(unit))).As().Map(unit))
                | @catch(error => error.Only(RhinoReason.Unfinished, RhinoReason.Missing) && RhinoDoc.Live(serial).IsNone, static _ => unitIO)).Scoped(scope).OnMainThread)
            from post in coalesce switch {
                true => MainLoop.Mailbox<uint, IO<Unit>>(static changes => Calls.Each(toSeq(changes.Values)).Map(unit)),
                false => IO.pure(fun(static (uint _, IO<Unit> work) => work)),
            }
            from closed in Closing.WithHeadless(headless).Marks().Within(serial => Scopes.Clear(follows, serial))
            from arrived in (Created.WithHeadless(headless).Marks()
                    + Opened.WithHeadless(headless).Choose(static args => !args.Merge && !args.Reference ? DocumentSerial(args) : None))
                .Within(serial => post(serial, followed(serial)))
            from present in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: headless.HasFlag(HeadlessSources.Documents))))
            from started in Calls.Each(present.Map(doc => followed(doc.RuntimeSerialNumber)))
            select unit)).As().OnMainThread;

    // --- [DOCUMENTS]

    public static DocumentEvent<DocumentEventArgs> Created { get; } = Watched(
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.NewDocument += h, h => watcher.NewDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentEventArgs> Closing { get; } = Watched(
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.CloseDocument += h, h => watcher.CloseDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentOpenEventArgs> Opening { get; } = Watched(
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.BeginOpenDocument += h, h => watcher.BeginOpenDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentOpenEventArgs> Opened { get; } = Watched(
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.EndOpenDocument += h, h => watcher.EndOpenDocument -= h), DocumentSerial);

    public static DocumentEvent<DocumentOpenEventArgs> ViewsReady { get; } = Raised<DocumentOpenEventArgs>(
        static h => RhinoDoc.EndOpenDocumentInitialViewUpdate += h, static h => RhinoDoc.EndOpenDocumentInitialViewUpdate -= h, DocumentSerial);

    public static DocumentEvent<DocumentSave> Saving { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.BeginSaveDocument += h, static h => RhinoDoc.BeginSaveDocument -= h)
            .Choose(DocumentSave.Of)
            .Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentSave> Saved { get; } =
        HostEvent.Of<DocumentSaveEventArgs>(static h => RhinoDoc.EndSaveDocument += h, static h => RhinoDoc.EndSaveDocument -= h)
            .Choose(DocumentSave.Of)
            .Documented(static save => Some(save.Document));

    public static DocumentEvent<DocumentEventArgs> Activated { get; } = Raised<DocumentEventArgs>(
        static h => RhinoDoc.ActiveDocumentChanged += h, static h => RhinoDoc.ActiveDocumentChanged -= h, DocumentSerial);

    public static DocumentEvent<DocumentEventArgs> PropertiesChanged { get; } = Raised<DocumentEventArgs>(
        static h => RhinoDoc.DocumentPropertiesChanged += h, static h => RhinoDoc.DocumentPropertiesChanged -= h, DocumentSerial);

    [Description("Raised once a file is read, before its views are drawn")]
    public static DocumentEvent<(RhinoDoc Document, bool Merge)> ViewsPreparing { get; } = NativeEvents.Of(rhino_event_flags.before_post_read_view_update,
        static raised => NativeEvents.Opened(raised->document).Map(document => (Document: document, Merge: raised->data.document.merge)),
        static change => Conversions.Serial(change.Document));

    [Description("Rhino acts on another document")]
    public static DocumentEvent<(Option<RhinoDoc> Document, Option<RhinoDoc> Previous, uint PreviousSerialNumber)> TargetChanged { get; } = Switched(rhino_event_flags.target_doc_changed);

    [Description("Windows and panels that stay open beside the model act on another document")]
    public static DocumentEvent<(Option<RhinoDoc> Document, Option<RhinoDoc> Previous, uint PreviousSerialNumber)> ModelessTargetChanged { get; } =
        Switched(rhino_event_flags.modeless_user_interface_doc_changed);

    public static DocumentEvent<UnitsChangedWithScalingEventArgs> UnitsChanged { get; } = Raised<UnitsChangedWithScalingEventArgs>(
        static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h, static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.UserStringChangedArgs> UserTextChanged { get; } = Raised<RhinoDoc.UserStringChangedArgs>(
        static h => RhinoDoc.UserStringChanged += h, static h => RhinoDoc.UserStringChanged -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<RhinoDoc.WorksessionFileChangedEventArgs> WorksessionChanged { get; } = Raised<RhinoDoc.WorksessionFileChangedEventArgs>(
        static h => RhinoDoc.WorksessionFileChanged += h, static h => RhinoDoc.WorksessionFileChanged -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<UndoChange> UndoRedone { get; } =
        HostEvent.Of<UndoRedoEventArgs>(static h => Command.UndoRedo += h, static h => Command.UndoRedo -= h)
            .Choose(UndoChange.Of)
            .Documented(static change => Some(change.DocumentSerialNumber));

    // --- [OBJECTS]

    public static DocumentEvent<ObjectTableChange> ObjectAdded { get; } = Objects(static (watcher, h) => watcher.AddRhinoObject += h, static (watcher, h) => watcher.AddRhinoObject -= h);

    public static DocumentEvent<ObjectTableChange> ObjectDeleted { get; } = Objects(static (watcher, h) => watcher.DeleteRhinoObject += h, static (watcher, h) => watcher.DeleteRhinoObject -= h);

    public static DocumentEvent<ObjectTableChange> ObjectUndeleted { get; } = Objects(static (watcher, h) => watcher.UndeleteRhinoObject += h, static (watcher, h) => watcher.UndeleteRhinoObject -= h);

    public static DocumentEvent<ObjectTableChange> ObjectPurged { get; } = Objects(static (watcher, h) => watcher.PurgeRhinoObject += h, static (watcher, h) => watcher.PurgeRhinoObject -= h);

    public static DocumentEvent<ObjectReplacement> ObjectReplacing { get; } = Watched(
        static watcher => HostEvent.Of(h => watcher.ReplaceRhinoObject += h, h => watcher.ReplaceRhinoObject -= h,
            Lending<RhinoReplaceObjectEventArgs, ObjectReplacement>(static (args, lent) => new(
                args.DocumentSerialNumber,
                new ObjectRevision(args.ObjectId, args.OldRhinoObject?.RuntimeSerialNumber ?? 0u),
                new ObjectRevision(args.NewRhinoObject?.Id ?? Guid.Empty, args.NewRhinoObject?.RuntimeSerialNumber ?? 0u)) { Lent = lent }), nameof(ObjectReplacing)),
        static change => Conversions.Present(change.DocumentSerialNumber));

    public static DocumentEvent<ObjectReplacement> ObjectReplaced { get; } = NativeEvents.Of(rhino_event_flags.object_replaced,
            static raised => Some(new ObjectReplacement(raised->document, NativeEvents.Revision(raised->data.@object.previous), NativeEvents.Revision(raised->data.@object.@object))),
            static change => Conversions.Present(change.DocumentSerialNumber))
        | new DocumentEvent<ObjectReplacement>(nameof(ObjectReplaced), static (headless, wanted, deliver) => {
            return Paired(
                Heard(ObjectReplacing).Choose(static change => Some((Key: (change.DocumentSerialNumber, change.Added.RuntimeSerialNumber), Value: change))),
                (Heard(ObjectAdded) + Heard(ObjectUndeleted)).Choose(static change => change.DocumentSerialNumber.Map(serial => (serial, change.Revision.RuntimeSerialNumber))),
                static change => Some(change.DocumentSerialNumber), nameof(ObjectReplaced)).Subscribe(deliver);

            HostEvent<T> Heard<T>(DocumentEvent<T> source) => new(source.Label, heard => source.Watch(headless, wanted, heard));
        }, static change => Conversions.Present(change.DocumentSerialNumber));

    public static DocumentEvent<TransformedObjects> ObjectsTransforming { get; } =
        HostEvent.Of<RhinoTransformObjectsEventArgs>(static h => RhinoDoc.BeforeTransformObjects += h, static h => RhinoDoc.BeforeTransformObjects -= h)
            .Choose(static args => Some(TransformedObjects.Of(args)))
            .Documented(static moved => moved.DocumentSerialNumber);

    public static DocumentEvent<TransformedObjects> ObjectsTransformed { get; } = Paired(
            ObjectsTransforming.Choose(static moved => Some((moved.TransformEventId, moved))),
            HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static h => RhinoDoc.AfterTransformObjects += h, static h => RhinoDoc.AfterTransformObjects -= h)
                .Choose(static after => Some(after.TransformEventId)),
            static moved => moved.DocumentSerialNumber, nameof(ObjectsTransformed))
        .Documented(static moved => moved.DocumentSerialNumber);

    public static DocumentEvent<AttributesChange> AttributesChanged { get; } =
        HostEvent.Of(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h,
                Lending<RhinoModifyObjectAttributesEventArgs, AttributesChange>(static (args, lent) => new(args, lent)), nameof(AttributesChanged))
            .Documented(static change => Conversions.Present(change.DocumentSerialNumber));

    [Description("`Cleared` counts the objects of a selection dropped as a whole, which then has no rows")]
    public static DocumentEvent<(uint DocumentSerialNumber, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, Option<int> Cleared)> SelectionChanged { get; } = NativeEvents.Of(
            rhino_event_flags.change_object_select_state | rhino_event_flags.clear_object_selection,
            static raised => Selection(raised->document,
                NativeEvents.Rows(raised->data.selection.selected, raised->data.selection.selected_count).Map(NativeEvents.Revision).Strict(),
                NativeEvents.Rows(raised->data.selection.deselected, raised->data.selection.deselected_count).Map(NativeEvents.Revision).Strict(),
                Conversions.Present(raised->kind is rhino_event_flags.clear_object_selection, raised->data.selection.cleared)),
            static change => Some(change.DocumentSerialNumber))
        | (HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                    .Choose(static args => Selection(Conversions.Unset(Conversions.Serial(args.Document)), Conversions.Rows(args.RhinoObjects).Map(ObjectRevision.Of).Strict(), [], None))
                + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h)
                    .Choose(static args => Selection(Conversions.Unset(Conversions.Serial(args.Document)), [], Conversions.Rows(args.RhinoObjects).Map(ObjectRevision.Of).Strict(), None))
                + HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                    .Choose(static args => Selection(Conversions.Unset(Conversions.Serial(args.Document)), [], [], Some(args.ObjectCount))))
            .Documented(static change => Some(change.DocumentSerialNumber));

    public static DocumentEvent<(uint DocumentSerialNumber, ObjectRevision Revision, MeshType Mesh)> ObjectMeshed { get; } = NativeEvents.Of(rhino_event_flags.update_object_mesh,
        static raised => Some((DocumentSerialNumber: raised->document, Revision: NativeEvents.Revision(raised->data.@object.@object), Mesh: (MeshType)raised->data.@object.mesh_type)),
        static change => Conversions.Present(change.DocumentSerialNumber));

    [Description("Custom render meshes of one object changed, or without one those of the document itself. `AllObjects` says that every mesh of the document is out of date")]
    public static DocumentEvent<(uint DocumentSerialNumber, Option<ObjectRevision> Revision, bool AllObjects)> RenderMeshesChanged { get; } = NativeEvents.Of(
        rhino_event_flags.custom_render_meshes_changed,
        static raised => Some((DocumentSerialNumber: raised->document,
            Revision: Conversions.Present(raised->data.@object.@object.serial is not 0u, NativeEvents.Revision(raised->data.@object.@object)),
            AllObjects: raised->data.@object.render_meshes is rhino_render_mesh_change.whole_document)),
        static change => Conversions.Present(change.DocumentSerialNumber));

    [Description("A decal was added, deleted or modified, by its CRC now and before")]
    public static DocumentEvent<(uint DocumentSerialNumber, ObjectRevision Revision, Option<uint> Crc, Option<uint> Previous)> DecalsChanged { get; } = NativeEvents.Of(
        rhino_event_flags.decal_changed,
        static raised => Some((DocumentSerialNumber: raised->document, Revision: NativeEvents.Revision(raised->data.@object.@object),
            Crc: Conversions.Present(raised->data.@object.decal), Previous: Conversions.Present(raised->data.@object.previous_decal))),
        static change => Conversions.Present(change.DocumentSerialNumber));

    public static DocumentEvent<(uint DocumentSerialNumber, ObjectRevision Revision)> UserDataTransformed { get; } = Touched(rhino_event_flags.user_data_transformed);

    public static DocumentEvent<(uint DocumentSerialNumber, ObjectRevision Revision)> ObjectMappingChanged { get; } = Touched(rhino_event_flags.object_texture_mapping_changed);

    public static DocumentEvent<RhinoObjectAnalysisModeChangedEventArgs> AnalysisModeChanged { get; } = Raised<RhinoObjectAnalysisModeChangedEventArgs>(
        static h => RhinoObject.AnalysisModeChanged += h, static h => RhinoObject.AnalysisModeChanged -= h, static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.TextureMappingEventArgs> MappingChanged { get; } = Raised<RhinoDoc.TextureMappingEventArgs>(
        static h => RhinoDoc.TextureMappingEvent += h, static h => RhinoDoc.TextureMappingEvent -= h, static args => Conversions.Serial(args.Document));

    // --- [TABLES]

    [Description("""
        Asks before Rhino deletes layers. The answer names those that may go, and another plug-in can keep more of them. Without a dialog where `Quiet` is true.
        Rhino can ask on any thread, and the document must not be changed meanwhile
        """)]
    public static IO<Unit> FilterLayerDeletion(
        Func<(RhinoDoc Document, Seq<Layer> Layers, bool Quiet), Seq<Layer>> deletable, Option<RhinoDoc> document = default, HeadlessSources headless = HeadlessSources.Application)
        => NativeEvents.Watched(
            nameof(FilterLayerDeletion), rhino_event_flags.delete_layer_check, document.IsSome ? HeadlessSources.All : headless,
            document.Bind(static doc => Conversions.Serial(doc)), rhino_event_delivery.any_thread, raised => {
                rhino_layer_deletion_event asked = raised->data.layer_deletion;
                Span<int> layers = new(asked.layers, checked((int)asked.count));
                Seq<int> indices = [.. layers];
                HashSet<int> allowed = NativeEvents.Opened(raised->document).Map(doc => toHashSet(deletable((
                    doc, indices.Choose(index => Optional(doc.Layers.FindIndex(index))).Strict(), asked.quiet)).Map(static layer => layer.Index))).IfNone([]);
                indices.Map(index => allowed.Contains(index) ? index : -1).Strict().AsSpan().CopyTo(layers);
                return rhino_status.done;
            });

    public static DocumentEvent<LayerTableEventArgs> LayersChanged { get; } = Raised<LayerTableEventArgs>(
        static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<LinetypeTableEventArgs> LinetypesChanged { get; } = Raised<LinetypeTableEventArgs>(
        static h => RhinoDoc.LinetypeTableEvent += h, static h => RhinoDoc.LinetypeTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<HatchPatternTableEventArgs> HatchPatternsChanged { get; } = Raised<HatchPatternTableEventArgs>(
        static h => RhinoDoc.HatchPatternTableEvent += h, static h => RhinoDoc.HatchPatternTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<DimStyleTableEventArgs> DimensionStylesChanged { get; } = Raised<DimStyleTableEventArgs>(
        static h => RhinoDoc.DimensionStyleTableEvent += h, static h => RhinoDoc.DimensionStyleTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<SectionStyleTableEventArgs> SectionStylesChanged { get; } = Raised<SectionStyleTableEventArgs>(
        static h => RhinoDoc.SectionStyleTableEvent += h, static h => RhinoDoc.SectionStyleTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MaterialTableEventArgs> MaterialsChanged { get; } = Raised<MaterialTableEventArgs>(
        static h => RhinoDoc.MaterialTableEvent += h, static h => RhinoDoc.MaterialTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<(RenderContentKind Kind, RhinoDoc.RenderContentTableEventArgs Change)> ContentsChanged { get; } =
        (Content(RenderContentKind.Material, static h => RhinoDoc.RenderMaterialsTableEvent += h, static h => RhinoDoc.RenderMaterialsTableEvent -= h)
            + Content(RenderContentKind.Environment, static h => RhinoDoc.RenderEnvironmentTableEvent += h, static h => RhinoDoc.RenderEnvironmentTableEvent -= h)
            + Content(RenderContentKind.Texture, static h => RhinoDoc.RenderTextureTableEvent += h, static h => RhinoDoc.RenderTextureTableEvent -= h))
        .Documented(static change => Conversions.Serial(change.Change.Document));

    private static HostEvent<(RenderContentKind Kind, RhinoDoc.RenderContentTableEventArgs Change)> Content(
        RenderContentKind kind, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> add, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> remove)
        => HostEvent.Of(add, remove, kind.ToString()).Choose(args => Some((Kind: kind, Change: args)));

    public static DocumentEvent<LightTableEventArgs> LightsChanged { get; } = Raised<LightTableEventArgs>(
        static h => RhinoDoc.LightTableEvent += h, static h => RhinoDoc.LightTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<GroupTableEventArgs> GroupsChanged { get; } = Raised<GroupTableEventArgs>(
        static h => RhinoDoc.GroupTableEvent += h, static h => RhinoDoc.GroupTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<InstanceDefinitionTableEventArgs> BlocksChanged { get; } = Raised<InstanceDefinitionTableEventArgs>(
        static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupTableEventArgs> MarkupsChanged { get; } = Raised<MarkupTableEventArgs>(
        static h => RhinoDoc.MarkupTableEvent += h, static h => RhinoDoc.MarkupTableEvent -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<MarkupViewChangedEventArgs> MarkupViewChanged { get; } = Raised<MarkupViewChangedEventArgs>(
        static h => RhinoDoc.MarkupViewChanged += h, static h => RhinoDoc.MarkupViewChanged -= h, static args => Conversions.Serial(args.Document));

    public static DocumentEvent<PageViewGroupTableEventArgs> PageGroupsChanged { get; } = Raised<PageViewGroupTableEventArgs>(
        static h => RhinoDoc.PageViewGroupTableEvent += h, static h => RhinoDoc.PageViewGroupTableEvent -= h, static args => Conversions.Serial(args.Document));

    // --- [SOURCES]

    private static DocumentEvent<TArgs> Raised<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Func<TArgs, Option<uint>> document, [CallerMemberName] string label = "")
        => HostEvent.Of(add, remove, label).Documented(document);

    private static DocumentEvent<TArgs> Watched<TArgs>(Func<EventWatcher, HostEvent<TArgs>> watch, Func<TArgs, Option<uint>> document, [CallerMemberName] string label = "")
        => new(label, (sources, wanted, deliver) => when(
                IO.lift(() => !RhinoApp.IsRunningHeadless || sources.HasFlag(HeadlessSources.Application)),
                Scopes.Attached((sources.HasFlag(HeadlessSources.Documents) ? s_allDocumentsWatcher : s_visibleWatcher).Acquire
                    .Bind(watcher => watch(watcher).Choose(args => Conversions.Present(wanted.IsNone || document(args) == wanted, args)).Subscribe(deliver)))).As(),
            document);

    private static Option<uint> DocumentSerial(DocumentEventArgs args) => Conversions.Present(args.DocumentSerialNumber);

    private static DocumentEvent<ObjectTableChange> Objects(
        Action<EventWatcher, EventHandler<RhinoObjectEventArgs>> add, Action<EventWatcher, EventHandler<RhinoObjectEventArgs>> remove, [CallerMemberName] string label = "")
        => Watched(watcher => HostEvent.Of<RhinoObjectEventArgs>(h => add(watcher, h), h => remove(watcher, h)).Choose(static args => Some(ObjectTableChange.Of(args))),
            static change => change.DocumentSerialNumber, label);

    private static DocumentEvent<(uint DocumentSerialNumber, ObjectRevision Revision)> Touched(rhino_event_flags kind, [CallerMemberName] string label = "")
        => NativeEvents.Of(kind, static raised => Some((DocumentSerialNumber: raised->document, Revision: NativeEvents.Revision(raised->data.@object.@object))),
            static change => Conversions.Present(change.DocumentSerialNumber), label: label);

    private static DocumentEvent<(Option<RhinoDoc> Document, Option<RhinoDoc> Previous, uint PreviousSerialNumber)> Switched(rhino_event_flags kind, [CallerMemberName] string label = "")
        => NativeEvents.Of(kind,
            static raised => Some((Document: NativeEvents.Opened(raised->document), Previous: NativeEvents.Opened(raised->data.document.previous), PreviousSerialNumber: raised->data.document.previous)),
            static change => change.Document.Bind(static document => Conversions.Serial(document)), label: label);

    private static Option<(uint DocumentSerialNumber, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, Option<int> Cleared)> Selection(
        uint document, Seq<ObjectRevision> selected, Seq<ObjectRevision> deselected, Option<int> cleared)
        => Conversions.Present(document is not 0u && !(selected.IsEmpty && deselected.IsEmpty && cleared.IsNone), (document, selected, deselected, cleared));

    private static Func<Action<TFacts>, EventHandler<TArgs>> Lending<TArgs, TFacts>(Func<TArgs, StrongBox<TArgs?>, TFacts> read) where TArgs : EventArgs
        => deliver => (_, args) => {
            StrongBox<TArgs?> lent = new(args);
            try {
                deliver(read(args, lent));
            } finally {
                Volatile.Write(ref lent.Value, value: null);
            }
        };

    internal static HostEvent<TValue> Paired<TKey, TValue>(
        HostEvent<(TKey Key, TValue Value)> opening, HostEvent<TKey> finished, Func<TValue, Option<uint>> document, string label) where TKey : notnull
        => new(label, deliver => Scopes.Attached(
            from pending in IO.lift(static () => new ConcurrentDictionary<TKey, (TValue Value, bool OnMainThread)>())
            let forget = fun((Func<(TValue Value, bool OnMainThread), bool> ended) => toSeq(pending).Filter(entry => ended(entry.Value)).Iter(entry => ignore(pending.TryRemove(entry))))
            from opened in opening.Subscribe(raised => pending[raised.Key] = (raised.Value, RhinoApp.IsOnMainThread))
            from settled in finished.Choose(key => pending.TryRemove(key, out (TValue Value, bool OnMainThread) held) ? Some(held.Value) : Option<TValue>.None).Subscribe(deliver)
            from idle in MainLoop.Idle.Choose(_ => Conversions.Present(!pending.IsEmpty, unit)).Subscribe(_ => forget(static held => held.OnMainThread))
            from closed in Closing.WithHeadless().Marks().Subscribe(serial => forget(held => document(held.Value) == Some(serial)))
            select unit));
}
