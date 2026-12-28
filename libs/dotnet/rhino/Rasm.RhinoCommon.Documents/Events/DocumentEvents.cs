using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed record ContentTableChange(RenderContentKind Kind, RhinoDoc.RenderContentTableEventArgs Change);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentEvents {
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

    internal static readonly Seq<(rhino_rendering_info Setting, HostEvent<RenderPropertyChangedEvent> Changed)> s_renderPropertyEvents = [
        (rhino_rendering_info.render_channels, HostEvent.Of<RenderPropertyChangedEvent>(static h => RenderChannels.Changed += h, static h => RenderChannels.Changed -= h)),
        (rhino_rendering_info.safe_frame, HostEvent.Of<RenderPropertyChangedEvent>(static h => SafeFrame.Changed += h, static h => SafeFrame.Changed -= h)),
        (rhino_rendering_info.ground_plane, HostEvent.Of<RenderPropertyChangedEvent>(static h => GroundPlane.Changed += h, static h => GroundPlane.Changed -= h)),
        (rhino_rendering_info.skylight, HostEvent.Of<RenderPropertyChangedEvent>(static h => Skylight.Changed += h, static h => Skylight.Changed -= h)),
        (rhino_rendering_info.sun, HostEvent.Of<RenderPropertyChangedEvent>(static h => Sun.Changed += h, static h => Sun.Changed -= h)),
    ];

    private static readonly SharedWatcher s_visibleWatcher = new(includeHeadlessDocuments: false);
    private static readonly SharedWatcher s_allDocumentsWatcher = new(includeHeadlessDocuments: true);

    // --- [DOCUMENTS]

    public static WatchedEvent<DocumentEventArgs> Created { get; } = Watched(
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.NewDocument += h, h => watcher.NewDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentEventArgs> Closing { get; } = Watched(
        static watcher => HostEvent.Of<DocumentEventArgs>(h => watcher.CloseDocument += h, h => watcher.CloseDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opening { get; } = Watched(
        static watcher => HostEvent.Of<DocumentOpenEventArgs>(h => watcher.BeginOpenDocument += h, h => watcher.BeginOpenDocument -= h), DocumentSerial);

    public static WatchedEvent<DocumentOpenEventArgs> Opened { get; } = Watched(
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

    public static EventRow<TEvent>.Watched RenderSettingsChanged<TEvent, TChange>(
        Func<RhinoDoc, rhino_rendering_info, TChange> change, params Seq<rhino_rendering_info> settings)
        where TEvent : class where TChange : class, TEvent {
        bool Includes(rhino_rendering_info setting) => settings.IsEmpty || settings.Exists(held => held == setting);
        return EventRow.Of<TEvent, RaisedEvent.OfDocument, TChange>(rhino_event_flags.rendering_settings_changed,
            raised => raised.Document.Filter(_ => Includes(raised.Setting)).Map(doc => change(doc, raised.Setting))) with {
            Fallback = Some(Monoid.combine(s_renderPropertyEvents.Filter(row => Includes(row.Setting))
                .Map(row => row.Changed.Choose(args => Optional(args.Document).Map<TEvent>(doc => change(doc, row.Setting)))))),
        };
    }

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

    public static HostEvent<Unit> ModelChanged(RhinoDoc doc)
        => DocumentMark.Touches(doc).Choose(static change => Conversions.Present(change.Rescan || !change.Objects.IsEmpty, unit)) + UnitsChanged.In(doc).Signal();

    public static IO<Unit> Each(Func<RhinoDoc, IO<Unit>> follow, HeadlessSources headless = HeadlessSources.Application, bool coalesce = true)
        => when(IO.lift(() => headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless), Scopes.Attached(
            from scope in IO.env
            from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
            let followed = fun((uint serial) => IO.lift(() => RhinoDoc.Live(serial)).Bind(live => live.Traverse(doc =>
                Scopes.Replace(follows, serial, doc.Follow(follow(doc)).Map(unit))).As().Map(unit))
                .Catch(error => error.Only(RhinoReason.Unfinished, RhinoReason.Missing) && RhinoDoc.Live(serial).IsNone, static _ => unitIO).As().Scoped(scope).OnMainThread)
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

    // --- [OBJECTS]

    public static WatchedEvent<ObjectTableChange> ObjectAdded { get; } = Objects(static (watcher, h) => watcher.AddRhinoObject += h, static (watcher, h) => watcher.AddRhinoObject -= h);

    public static WatchedEvent<ObjectTableChange> ObjectDeleted { get; } = Objects(static (watcher, h) => watcher.DeleteRhinoObject += h, static (watcher, h) => watcher.DeleteRhinoObject -= h);

    public static WatchedEvent<ObjectTableChange> ObjectUndeleted { get; } = Objects(static (watcher, h) => watcher.UndeleteRhinoObject += h, static (watcher, h) => watcher.UndeleteRhinoObject -= h);

    public static WatchedEvent<ObjectTableChange> ObjectPurged { get; } = Objects(static (watcher, h) => watcher.PurgeRhinoObject += h, static (watcher, h) => watcher.PurgeRhinoObject -= h);

    public static WatchedEvent<ObjectReplacement> ObjectReplacing { get; } = Watched(
        static watcher => HostEvent.Of(h => watcher.ReplaceRhinoObject += h, h => watcher.ReplaceRhinoObject -= h,
            ObjectReplacement.Delivered(static args => new ObjectReplacement(args)), nameof(ObjectReplacing)),
        static change => Conversions.Present(change.DocumentSerialNumber));

    public static WatchedEvent<ObjectEvent.Replaced> ObjectReplaced { get; } = ObjectEvent.Events.Of<ObjectEvent.Replaced>();

    public static WatchedEvent<ObjectEvent.MeshUpdated> ObjectMeshed { get; } = ObjectEvent.Events.Of<ObjectEvent.MeshUpdated>();

    public static WatchedEvent<ObjectEvent.DecalChanged> DecalsChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.DecalChanged>();

    public static WatchedEvent<ObjectEvent.UserDataTransformed> UserDataTransformed { get; } = ObjectEvent.Events.Of<ObjectEvent.UserDataTransformed>();

    public static WatchedEvent<ObjectEvent.CustomRenderMeshesChanged> RenderMeshesChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.CustomRenderMeshesChanged>();

    public static WatchedEvent<ObjectEvent.TextureMappingChanged> ObjectMappingChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.TextureMappingChanged>();

    public static DocumentEvent<RhinoTransformObjectsEventArgs> ObjectsTransforming { get; } =
        HostEvent.Of<RhinoTransformObjectsEventArgs>(static h => RhinoDoc.BeforeTransformObjects += h, static h => RhinoDoc.BeforeTransformObjects -= h).Documented(static args =>
            (Conversions.Rows(args.Objects) + Conversions.Rows(args.GripOwners)).Choose(static item => Conversions.Serial(item.Document)).Head);

    public static DocumentEvent<TransformedObjects> ObjectsTransformed { get; } = Paired(
            ObjectsTransforming.Choose(static args => Some((args.TransformEventId, TransformedObjects.Of(args)))),
            HostEvent.Of<RhinoAfterTransformObjectsEventArgs>(static h => RhinoDoc.AfterTransformObjects += h, static h => RhinoDoc.AfterTransformObjects -= h)
                .Choose(static after => Some(after.TransformEventId)),
            static moved => moved.Document, nameof(ObjectsTransformed))
        .Documented(static moved => moved.Document);

    public static DocumentEvent<AttributesChange> AttributesChanged { get; } =
        HostEvent.Of(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h,
                AttributesChange.Delivered(static args => new AttributesChange(args)), nameof(AttributesChanged))
            .Documented(static change => Conversions.Present(change.DocumentSerialNumber));

    public static WatchedEvent<ObjectEvent.SelectionChanged> SelectionChanged { get; } = ObjectEvent.Events.Of<ObjectEvent.SelectionChanged>();

    public static DocumentEvent<RhinoObjectAnalysisModeChangedEventArgs> AnalysisModeChanged { get; } = Raised<RhinoObjectAnalysisModeChangedEventArgs>(
        static h => RhinoObject.AnalysisModeChanged += h, static h => RhinoObject.AnalysisModeChanged -= h, static args => Conversions.Present(args.DocumentSerialNumber));

    public static DocumentEvent<RhinoDoc.TextureMappingEventArgs> MappingChanged { get; } = Raised<RhinoDoc.TextureMappingEventArgs>(
        static h => RhinoDoc.TextureMappingEvent += h, static h => RhinoDoc.TextureMappingEvent -= h, static args => Conversions.Serial(args.Document));

    // --- [TABLES]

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

    public static DocumentEvent<ContentTableChange> ContentsChanged { get; } =
        (Content(RenderContentKind.Material, static h => RhinoDoc.RenderMaterialsTableEvent += h, static h => RhinoDoc.RenderMaterialsTableEvent -= h)
            + Content(RenderContentKind.Environment, static h => RhinoDoc.RenderEnvironmentTableEvent += h, static h => RhinoDoc.RenderEnvironmentTableEvent -= h)
            + Content(RenderContentKind.Texture, static h => RhinoDoc.RenderTextureTableEvent += h, static h => RhinoDoc.RenderTextureTableEvent -= h))
        .Documented(static change => Conversions.Serial(change.Change.Document));

    private static HostEvent<ContentTableChange> Content(
        RenderContentKind kind, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> add, Action<EventHandler<RhinoDoc.RenderContentTableEventArgs>> remove)
        => HostEvent.Of(add, remove, kind.ToString()).Choose(args => Some(new ContentTableChange(kind, args)));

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

    private static WatchedEvent<TArgs> Watched<TArgs>(Func<EventWatcher, HostEvent<TArgs>> watch, Func<TArgs, Option<uint>> document, [CallerMemberName] string label = "")
        => new(label, (sources, wanted, deliver) => when(
                IO.lift(() => !RhinoApp.IsRunningHeadless || sources.HasFlag(HeadlessSources.Application)),
                Scopes.Attached((sources.HasFlag(HeadlessSources.Documents) ? s_allDocumentsWatcher : s_visibleWatcher).Acquire
                    .Bind(watcher => watch(watcher).Choose(args => Conversions.Present(wanted.IsNone || document(args) == wanted, args)).Subscribe(deliver)))).As(),
            document);

    private static Option<uint> DocumentSerial(DocumentEventArgs args) => Conversions.Present(args.DocumentSerialNumber);

    private static WatchedEvent<ObjectTableChange> Objects(
        Action<EventWatcher, EventHandler<RhinoObjectEventArgs>> add, Action<EventWatcher, EventHandler<RhinoObjectEventArgs>> remove, [CallerMemberName] string label = "")
        => Watched(watcher => HostEvent.Of<RhinoObjectEventArgs>(h => add(watcher, h), h => remove(watcher, h)).Choose(static args => Some(ObjectTableChange.Of(args))),
            static change => change.Document, label);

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
