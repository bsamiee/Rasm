using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MouseEventKind { Move = 0, EndMove = 1, Down = 2, EndDown = 3, Up = 4, EndUp = 5, DoubleClick = 6, Enter = 7, Hover = 8, Leave = 9 }

public enum ContentText { Name = (int)rasm_rhino_content_text.name, Notes = (int)rasm_rhino_content_text.notes, Tags = (int)rasm_rhino_content_text.tags }

[Flags]
public enum HeadlessEventSources {
    None = (int)rasm_rhino_headless_flags.none,
    Documents = (int)rasm_rhino_headless_flags.documents,
    Application = (int)rasm_rhino_headless_flags.application,
    All = Documents | Application,
}

public enum RenderMeshChange {
    SingleObject = (int)rasm_rhino_render_mesh_change.single_object,
    WholeDocument = (int)rasm_rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (int)rasm_rhino_render_mesh_change.document_render_meshes,
}

// --- [MODELS] --------------------------------------------------------------------------

public record HostEvent<TArgs>(string Label, Func<Func<TArgs, IO<Unit>>, IO<Unit>> Attach) {
    public HostEvent<TValue> Choose<TValue>(Func<TArgs, Option<TValue>> choose)
        => new(Label, deliver => Attach(args => IO.lift(() => choose(args)).Bind(chosen => chosen.Match(deliver, static () => IO.pure(unit)))));

    public HostEvent<Unit> Signal => Choose(static _ => Some(unit));

    public HostEvent<HashMap<TKey, TValue>> Coalesced<TKey, TValue>(Func<TArgs, TKey> key, Func<TArgs, TValue> value)
        => new(Label, deliver =>
            Mailboxes.Idle(deliver).Bind(post => Attach(args => post(key(args), value(args)))));

    public HostEvent<TArgs> DistinctUntilChanged<TKey, TMark>(Func<TArgs, TKey> key, Func<TArgs, TMark> mark) where TKey : notnull
        => new(Label, deliver =>
            IO.lift(static () => Atom((Marks: HashMap<TKey, TMark>(), Repeated: false))).Bind(seen => Attach(args =>
                from raised in IO.lift(() => (Key: key(args), Mark: mark(args)))
                from latest in seen.SwapIO(held => (held.Marks.AddOrUpdate(raised.Key, raised.Mark), held.Marks.Find(raised.Key) == Some(raised.Mark)))
                from delivered in unless(latest.Repeated, deliver(args)).As()
                select unit)));
}

public sealed record DocumentEvent<TArgs>(string Label, Func<Func<TArgs, IO<Unit>>, IO<Unit>> Attach, Func<TArgs, Option<uint>> Serial)
    : HostEvent<TArgs>(Label, Attach) {

    public HostEvent<TArgs> In(uint serial) => Choose(args => Conversions.Present(Serial(args) == Some(serial), args));
}

[SupportedOSPlatform("macos")]
public sealed record EventFamily<TEvent> : HostEvent<TEvent> {
    internal EventFamily(string label, Option<Guid> subject, params EventRow<TEvent>[] rows)
        : this(label, subject, HeadlessEventSources.All, rows.ToFrozenDictionary(static row => row.Kind)) { }

    private EventFamily(string label, Option<Guid> subject, HeadlessEventSources headless, FrozenDictionary<rasm_rhino_event_kind, EventRow<TEvent>> rows)
        : base(label, deliver => Registered(label, subject, headless, rows, observeInline: false, raised => Session.Start(IO.pure(raised).Bind(deliver), label)))
        => (Subject, Headless, Rows) = (subject, headless, rows);

    private Option<Guid> Subject { get; }

    private HeadlessEventSources Headless { get; }

    private FrozenDictionary<rasm_rhino_event_kind, EventRow<TEvent>> Rows { get; }

    public EventFamily<TCase> Of<TCase>() where TCase : TEvent
        => new(Label, Subject, Headless, Rows.Values.Where(static row => typeof(TCase).IsAssignableFrom(row.Case))
            .ToFrozenDictionary(static row => row.Kind,
                static row => new EventRow<TCase>(row.Kind, row.Case, raw => row.Decode(raw).Bind(static raised => raised is TCase found ? Some(found) : None))));

    public EventFamily<TEvent> WithHeadless(HeadlessEventSources sources) => new(Label, Subject, sources, Rows);

    public IO<Unit> Observe(Action<TEvent> read) => Registered(Label, Subject, Headless, Rows, observeInline: true, read);

    private static IO<Unit> Registered(
        string label, Option<Guid> subject, HeadlessEventSources headless, FrozenDictionary<rasm_rhino_event_kind, EventRow<TEvent>> rows, bool observeInline, Action<TEvent> read)
        => rows.Count is 0
            ? IO.pure(unit)
            : Subscriptions.Registered(rows.Keys.Aggregate(0UL, static (mask, kind) => mask | (1UL << (int)kind)), headless, subject, label, observeInline,
                raw => ignore(rows.TryGetValue(raw.kind, out EventRow<TEvent>? row) ? row.Decode(raw).Iter(read) : Session.Failed(Fault.Of(RhinoReason.Unsupported, raw.kind), label)));
}

public sealed record HostQuestion<TArgs, TAnswer>(string Label, Func<Func<TArgs, TAnswer>, IO<Unit>> Attach);

[SmartEnum]
public sealed partial class AliasChange {
    public static readonly AliasChange Added = new(rasm_rhino_alias_event.added);
    public static readonly AliasChange Deleted = new(rasm_rhino_alias_event.deleted);
    public static readonly AliasChange Undeleted = new(rasm_rhino_alias_event.undeleted);
    public static readonly AliasChange Modified = new(rasm_rhino_alias_event.modified);
    public static readonly AliasChange Sorted = new(rasm_rhino_alias_event.sorted);
    public static readonly AliasChange Current = new(rasm_rhino_alias_event.current);

    internal rasm_rhino_alias_event Lowered { get; }
}

[SmartEnum]
public sealed partial class RenderSetting {
    public static readonly RenderSetting Dithering = new(rasm_rhino_rendering_info.dithering);
    public static readonly RenderSetting CustomReflectiveEnvironment = new(rasm_rhino_rendering_info.custom_reflective_environment);
    public static readonly RenderSetting RhinoSettings = new(rasm_rhino_rendering_info.rhino_settings);
    public static readonly RenderSetting RenderChannels = new(rasm_rhino_rendering_info.render_channels);
    public static readonly RenderSetting SafeFrame = new(rasm_rhino_rendering_info.safe_frame);
    public static readonly RenderSetting GroundPlane = new(rasm_rhino_rendering_info.ground_plane);
    public static readonly RenderSetting Skylight = new(rasm_rhino_rendering_info.skylight);
    public static readonly RenderSetting Sun = new(rasm_rhino_rendering_info.sun);
    public static readonly RenderSetting BackgroundEnvironment = new(rasm_rhino_rendering_info.background_environment);
    public static readonly RenderSetting CustomSkylightEnvironment = new(rasm_rhino_rendering_info.custom_skylight_environment);
    public static readonly RenderSetting GammaLinearWorkflow = new(rasm_rhino_rendering_info.gamma_linear_workflow);
    public static readonly RenderSetting PostEffects = new(rasm_rhino_rendering_info.post_effects);

    internal rasm_rhino_rendering_info Lowered { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ObjectEvent {
    public sealed record MeshUpdated(RhinoObject Owner, MeshType Mesh) : ObjectEvent;

    public sealed record Replaced(Option<RhinoObject> Deleted, RhinoObject Added) : ObjectEvent;

    public sealed record SelectionChanged(Seq<RhinoObject> Selected, Seq<RhinoObject> Deselected) : ObjectEvent;

    public sealed record UserDataTransformed(RhinoObject Owner) : ObjectEvent;

    public sealed record CustomRenderMeshesChanged(RhinoDoc Document, Option<RhinoObject> Owner, RenderMeshChange Change) : ObjectEvent;

    public sealed record TextureMappingChanged(RhinoDoc Document, Guid Id, Option<RhinoObject> Owner) : ObjectEvent;

    public sealed record DecalChanged(RhinoObject Owner, Option<uint> Crc, Option<uint> Previous) : ObjectEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ViewEvent {
    public sealed record DisplayModeWritten(Guid Mode) : ViewEvent;

    public sealed record BeforePostReadViewUpdate(RhinoDoc Document, bool Merge) : ViewEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RuiFileEvent {
    public sealed record Opened(Guid File) : RuiFileEvent;

    public sealed record Closed(Guid File) : RuiFileEvent;

    public sealed record MacroAdded(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroDeleted(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroModified(Guid File, Guid Macro) : RuiFileEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ContentEvent {
    public sealed record TextChanged(Guid Content, Option<RhinoDoc> Document, ContentText Field, string Before, string After) : ContentEvent;

    public sealed record Selected(Seq<Guid> Contents, Seq<Guid> Editable, Guid Editor) : ContentEvent;

    public sealed record AutoDeletion(Guid Content, RhinoDoc Document, bool Entered) : ContentEvent;

    public sealed record AddedByUser(Seq<Guid> Contents, RhinoDoc Document, bool NameLoaded) : ContentEvent;

    public sealed record FilterChanged(RhinoDoc Document, Seq<Guid> ExcludedEngines) : ContentEvent;

    public sealed record BlossomBegan(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record BlossomEnded(Option<Guid> Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record GroupChanged(Guid Content, Option<RhinoDoc> Document, Guid Group, Guid Previous) : ContentEvent;

    public sealed record FactoryAdded(Guid ContentType, RenderContentKind Kind) : ContentEvent;

    public sealed record FactoriesAdded : ContentEvent;

    public sealed record FactoryDeleting(Guid ContentType, RenderContentKind Kind) : ContentEvent;

    public sealed record FactoryDeleted(RenderContentKind Kind) : ContentEvent;

    public sealed record DisplayUpdateBegan : ContentEvent;

    public sealed record DisplayUpdateEnded : ContentEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderingEvent {
    public sealed record SettingsChanged(RhinoDoc Document, RenderSetting Setting) : RenderingEvent;

    public sealed record RhinoSettingsChanged(RhinoDoc Document) : RenderingEvent;

    public sealed record Finished(Guid Session, Option<RhinoDoc> Document, bool Succeeded) : RenderingEvent;

    public sealed record EngineStateChanged(bool Busy) : RenderingEvent;

    public sealed record BakingCompleted : RenderingEvent;

    public sealed record PostEffectParameterChanged : RenderingEvent;

    public sealed record PostEffectSettingsChanged(RhinoDoc Document) : RenderingEvent;

    public sealed record TextureMappingsChanged(RhinoDoc Document, Guid Mapping) : RenderingEvent;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderWindowEvent {
    public sealed record ChannelChanged : RenderWindowEvent;

    public sealed record SessionStateChanged : RenderWindowEvent;

    public sealed record PostEffectProgressed : RenderWindowEvent;

    public sealed record HistogramChanged : RenderWindowEvent;

    public sealed record PostEffectToggled : RenderWindowEvent;
}

public sealed record LayerDeletion(RhinoDoc Document, Seq<Layer> Layers, bool Quiet);

public sealed record MouseEvent(MouseEventKind Kind, MouseCallbackEventArgs Args);

internal sealed record EventRow<TEvent>(rasm_rhino_event_kind Kind, Type Case, Func<rasm_rhino_event, Option<TEvent>> Decode);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MouseHook(Action<MouseEvent> deliver) : MouseCallback {
    protected override void OnMouseMove(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Move, e));

    protected override void OnEndMouseMove(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.EndMove, e));

    protected override void OnMouseDown(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Down, e));

    protected override void OnEndMouseDown(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.EndDown, e));

    protected override void OnMouseUp(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Up, e));

    protected override void OnEndMouseUp(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.EndUp, e));

    protected override void OnMouseDoubleClick(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.DoubleClick, e));

    protected override void OnMouseEnter(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Enter, e));

    protected override void OnMouseHover(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Hover, e));

    protected override void OnMouseLeave(MouseCallbackEventArgs e) => deliver(new MouseEvent(MouseEventKind.Leave, e));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class EventFields {

    // --- [READS]

    extension(rasm_rhino_event raised) {
        public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(raised.document));

        public Option<RhinoObject> Object => Found(raised.serial);

        public Seq<uint> Serials => [.. new ReadOnlySpan<uint>(raised.numbers, checked((int)raised.number_count))];

        public Seq<Guid> Ids => [.. new ReadOnlySpan<Guid>(raised.ids, checked((int)raised.id_count))];

        public int Split => checked((int)raised.split);

        public (string First, string Second) Texts {
            get {
                ReadOnlySpan<char> text = new(raised.text, checked((int)raised.text_count));
                return (new string(text[..raised.Split]), new string(text[raised.Split..]));
            }
        }

        public Seq<int> Layers => [.. new ReadOnlySpan<int>(raised.layers, checked((int)raised.layer_count))];

        public RenderContentKind ContentKind => (RenderContentKind)raised.value;

        // --- [ANSWERS]

        public Unit Allow(Seq<int> allowed) {
            Set<int> kept = toSet(allowed);
            raised.Layers.Map(layer => kept.Contains(layer) ? layer : -1).AsSpan().CopyTo(new Span<int>(raised.layers, checked((int)raised.layer_count)));
            return unit;
        }
    }

    public static Option<RhinoObject> Found(uint serial) => Optional(RhinoObject.FromRuntimeSerialNumber(serial));
}

public static class Subscriptions {

    // --- [HOSTS]

    public static HostEvent<TArgs> On<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => On<EventHandler<TArgs>, TArgs>(add, remove, static handler => handler, label);

    public static HostEvent<TArgs> On<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<EventHandler<TArgs>, THandler> adapt, [CallerArgumentExpression(nameof(add))] string label = "")
        where THandler : Delegate
        => new(label, deliver => Attached(add, remove, adapt((_, args) => Session.Start(IO.pure(args).Bind(deliver), label))));

    public static HostEvent<TArgs> Inline<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => Inline<EventHandler<TArgs>, TArgs>(add, remove, static handler => handler, label);

    public static HostEvent<TArgs> Inline<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<EventHandler<TArgs>, THandler> adapt, [CallerArgumentExpression(nameof(add))] string label = "")
        where THandler : Delegate
        => new(label, deliver => Attached(add, remove, adapt((_, args) => Session.Run(IO.pure(args).Bind(deliver), label))));

    public static IO<Unit> Observe<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Action<TArgs> read, [CallerArgumentExpression(nameof(add))] string label = "")
        => Attached(add, remove, (_, args) => Session.Run(() => fun(read)(args), unit, label));

    public static HostEvent<TArgs> Watched<TArgs>(Action<EventWatcher, EventHandler<TArgs>> add, [CallerArgumentExpression(nameof(add))] string label = "")
        => new(label, deliver =>
            from watcher in use(static () => new EventWatcher(includeHeadlessDocuments: true))
            from added in IO.lift(() => add(watcher, (_, args) => Session.Start(IO.pure(args).Bind(deliver), label)))
            select unit);

    public static DocumentEvent<MouseEvent> Mouse
        => new(
            nameof(Mouse),
            static deliver => use(() => new MouseHook(raised => Session.Run(IO.pure(raised).Bind(deliver))) { Enabled = true }, static hook => hook.Enabled = false).Map(unit),
            static raised => Conversions.Serial(raised.Args.View?.Document));

    private static IO<Unit> Attached<THandler>(Action<THandler> add, Action<THandler> remove, THandler handler) where THandler : Delegate
        => use(() => {
            add(handler);
            return handler;
        }, remove).Map(unit);

    // --- [FAMILIES]

    private static readonly FrozenDictionary<rasm_rhino_alias_event, AliasChange> s_aliasChanges = AliasChange.Items.ToFrozenDictionary(static item => item.Lowered);
    private static readonly FrozenDictionary<rasm_rhino_rendering_info, RenderSetting> s_renderSettings = RenderSetting.Items.ToFrozenDictionary(static item => item.Lowered);

    private static EventRow<TEvent> Case<TEvent, TCase>(rasm_rhino_event_kind kind, Func<rasm_rhino_event, Option<TCase>> decode) where TCase : TEvent
        => new(kind, typeof(TCase), raw => decode(raw).Map<TEvent>(static raised => raised));

    [SupportedOSPlatform("macos")]
    public static EventFamily<ObjectEvent> Objects { get; } =
        new(nameof(Objects), None,
            Case<ObjectEvent, ObjectEvent.MeshUpdated>(rasm_rhino_event_kind.update_object_mesh, static raw => from owner in raw.Object select new ObjectEvent.MeshUpdated(owner, (MeshType)raw.value)),
            Case<ObjectEvent, ObjectEvent.Replaced>(rasm_rhino_event_kind.object_replaced, static raw => from added in raw.Object select new ObjectEvent.Replaced(EventFields.Found(raw.previous), added)),
            Case<ObjectEvent, ObjectEvent.SelectionChanged>(rasm_rhino_event_kind.change_object_select_state, static raw => {
                Seq<uint> changes = raw.Serials;
                return Some(new ObjectEvent.SelectionChanged(
                    changes.Take(raw.Split).Choose(EventFields.Found).Strict(),
                    changes.Skip(raw.Split).Choose(EventFields.Found).Strict()));
            }),
            Case<ObjectEvent, ObjectEvent.UserDataTransformed>(rasm_rhino_event_kind.user_data_transformed, static raw => from owner in raw.Object select new ObjectEvent.UserDataTransformed(owner)),
            Case<ObjectEvent, ObjectEvent.CustomRenderMeshesChanged>(rasm_rhino_event_kind.custom_render_meshes_changed, static raw =>
                from document in raw.Document select new ObjectEvent.CustomRenderMeshesChanged(document, raw.Object, (RenderMeshChange)raw.value)),
            Case<ObjectEvent, ObjectEvent.TextureMappingChanged>(rasm_rhino_event_kind.object_texture_mapping_changed, static raw =>
                from document in raw.Document select new ObjectEvent.TextureMappingChanged(document, raw.id, raw.Object)),
            Case<ObjectEvent, ObjectEvent.DecalChanged>(rasm_rhino_event_kind.decal_changed, static raw =>
                from owner in raw.Object select new ObjectEvent.DecalChanged(owner, Conversions.Present(raw.value), Conversions.Present(raw.previous))));

    [SupportedOSPlatform("macos")]
    public static EventFamily<ViewEvent> Views { get; } =
        new(nameof(Views), None,
            Case<ViewEvent, ViewEvent.DisplayModeWritten>(rasm_rhino_event_kind.display_mode_written, static raw => Some(new ViewEvent.DisplayModeWritten(raw.id))),
            Case<ViewEvent, ViewEvent.BeforePostReadViewUpdate>(rasm_rhino_event_kind.before_post_read_view_update, static raw =>
                from document in raw.Document select new ViewEvent.BeforePostReadViewUpdate(document, raw.flag)));

    [SupportedOSPlatform("macos")]
    public static EventFamily<RuiFileEvent> RuiFiles { get; } =
        new(nameof(RuiFiles), None,
            Case<RuiFileEvent, RuiFileEvent.Opened>(rasm_rhino_event_kind.ui_file_open, static raw => Some(new RuiFileEvent.Opened(raw.id))),
            Case<RuiFileEvent, RuiFileEvent.Closed>(rasm_rhino_event_kind.ui_file_closed, static raw => Some(new RuiFileEvent.Closed(raw.id))),
            Case<RuiFileEvent, RuiFileEvent.MacroAdded>(rasm_rhino_event_kind.ui_file_macro_new, static raw => from macro in raw.Ids.Head select new RuiFileEvent.MacroAdded(raw.id, macro)),
            Case<RuiFileEvent, RuiFileEvent.MacroDeleted>(rasm_rhino_event_kind.ui_file_macro_delete, static raw => from macro in raw.Ids.Head select new RuiFileEvent.MacroDeleted(raw.id, macro)),
            Case<RuiFileEvent, RuiFileEvent.MacroModified>(rasm_rhino_event_kind.ui_file_macro_modified, static raw => from macro in raw.Ids.Head select new RuiFileEvent.MacroModified(raw.id, macro)));

    [SupportedOSPlatform("macos")]
    public static EventFamily<ApplicationEvent> Application { get; } =
        new(nameof(Application), None,
            Case<ApplicationEvent, ApplicationEvent.LazyTimer>(rasm_rhino_event_kind.lazy_timer, static _ => Some(new ApplicationEvent.LazyTimer())),
            Case<ApplicationEvent, ApplicationEvent.ModelessDocumentChanged>(rasm_rhino_event_kind.modeless_user_interface_doc_changed, static raw => Some(new ApplicationEvent.ModelessDocumentChanged(raw.Document))),
            Case<ApplicationEvent, ApplicationEvent.TargetDocumentChanged>(rasm_rhino_event_kind.target_doc_changed, static raw => Some(new ApplicationEvent.TargetDocumentChanged(raw.Document))),
            Case<ApplicationEvent, ApplicationEvent.AliasesChanged>(rasm_rhino_event_kind.alias_table, static raw =>
                from change in Optional(s_aliasChanges.GetValueOrDefault((rasm_rhino_alias_event)raw.value))
                let previous = raw.previous != 0 && raw.Texts is (var name, var macro) ? Some(new CommandAlias(name, macro, raw.flag)) : None
                select new ApplicationEvent.AliasesChanged(change, raw.index, previous)));

    [SupportedOSPlatform("macos")]
    public static EventFamily<ContentEvent> Contents { get; } =
        new(nameof(Contents), None,
            Case<ContentEvent, ContentEvent.TextChanged>(rasm_rhino_event_kind.content_text_changed, static raw => {
                (string before, string after) = raw.Texts;
                return Some(new ContentEvent.TextChanged(raw.id, raw.Document, (ContentText)raw.value, before, after));
            }),
            Case<ContentEvent, ContentEvent.Selected>(rasm_rhino_event_kind.content_selection, static raw => {
                Seq<Guid> contents = raw.Ids;
                return Some(new ContentEvent.Selected(contents.Take(raw.Split), contents.Skip(raw.Split), raw.id));
            }),
            Case<ContentEvent, ContentEvent.AutoDeletion>(rasm_rhino_event_kind.content_auto_deletion, static raw =>
                from document in raw.Document select new ContentEvent.AutoDeletion(raw.id, document, raw.flag)),
            Case<ContentEvent, ContentEvent.AddedByUser>(rasm_rhino_event_kind.content_added_by_user, static raw =>
                from document in raw.Document select new ContentEvent.AddedByUser(raw.Ids, document, raw.flag)),
            Case<ContentEvent, ContentEvent.FilterChanged>(rasm_rhino_event_kind.content_filter_changed, static raw =>
                from document in raw.Document select new ContentEvent.FilterChanged(document, raw.Ids)),
            Case<ContentEvent, ContentEvent.BlossomBegan>(rasm_rhino_event_kind.content_blossom_begin, static raw => Some(new ContentEvent.BlossomBegan(raw.id, raw.Document))),
            Case<ContentEvent, ContentEvent.BlossomEnded>(rasm_rhino_event_kind.content_blossom_end, static raw => Some(new ContentEvent.BlossomEnded(Conversions.Present(raw.id), raw.Document))),
            Case<ContentEvent, ContentEvent.GroupChanged>(rasm_rhino_event_kind.content_group_id_changed, static raw =>
                raw.Ids is [var grouped, var previous] ? Some(new ContentEvent.GroupChanged(raw.id, raw.Document, grouped, previous)) : None),
            Case<ContentEvent, ContentEvent.FactoryAdded>(rasm_rhino_event_kind.factory_added, static raw => Some(new ContentEvent.FactoryAdded(raw.id, raw.ContentKind))),
            Case<ContentEvent, ContentEvent.FactoriesAdded>(rasm_rhino_event_kind.all_factories_added, static _ => Some(new ContentEvent.FactoriesAdded())),
            Case<ContentEvent, ContentEvent.FactoryDeleting>(rasm_rhino_event_kind.factory_deleting, static raw => Some(new ContentEvent.FactoryDeleting(raw.id, raw.ContentKind))),
            Case<ContentEvent, ContentEvent.FactoryDeleted>(rasm_rhino_event_kind.factory_deleted, static raw => Some(new ContentEvent.FactoryDeleted(raw.ContentKind))),
            Case<ContentEvent, ContentEvent.DisplayUpdateBegan>(rasm_rhino_event_kind.display_update_begin, static _ => Some(new ContentEvent.DisplayUpdateBegan())),
            Case<ContentEvent, ContentEvent.DisplayUpdateEnded>(rasm_rhino_event_kind.display_update_ended, static _ => Some(new ContentEvent.DisplayUpdateEnded())));

    [SupportedOSPlatform("macos")]
    public static EventFamily<RenderingEvent> Rendering { get; } =
        new(nameof(Rendering), None,
            Case<RenderingEvent, RenderingEvent.SettingsChanged>(rasm_rhino_event_kind.rendering_settings_changed, static raw =>
                from document in raw.Document
                from setting in Optional(s_renderSettings.GetValueOrDefault((rasm_rhino_rendering_info)raw.value))
                select new RenderingEvent.SettingsChanged(document, setting)),
            Case<RenderingEvent, RenderingEvent.RhinoSettingsChanged>(rasm_rhino_event_kind.rhino_settings_changed, static raw =>
                from document in raw.Document select new RenderingEvent.RhinoSettingsChanged(document)),
            Case<RenderingEvent, RenderingEvent.Finished>(rasm_rhino_event_kind.rendering_finished, static raw => Some(new RenderingEvent.Finished(raw.id, raw.Document, raw.flag))),
            Case<RenderingEvent, RenderingEvent.EngineStateChanged>(rasm_rhino_event_kind.render_engine_state_changed, static raw => Some(new RenderingEvent.EngineStateChanged(raw.flag))),
            Case<RenderingEvent, RenderingEvent.BakingCompleted>(rasm_rhino_event_kind.asynchronous_baking_completed, static _ => Some(new RenderingEvent.BakingCompleted())),
            Case<RenderingEvent, RenderingEvent.PostEffectParameterChanged>(rasm_rhino_event_kind.post_effect_param_changed, static _ => Some(new RenderingEvent.PostEffectParameterChanged())),
            Case<RenderingEvent, RenderingEvent.PostEffectSettingsChanged>(rasm_rhino_event_kind.post_effect_settings_changed, static raw =>
                from document in raw.Document select new RenderingEvent.PostEffectSettingsChanged(document)),
            Case<RenderingEvent, RenderingEvent.TextureMappingsChanged>(rasm_rhino_event_kind.texture_mapping_table_changed, static raw =>
                from document in raw.Document select new RenderingEvent.TextureMappingsChanged(document, raw.id)));

    [SupportedOSPlatform("macos")]
    public static EventFamily<RenderWindowEvent> RenderWindow(Guid session)
        => new(nameof(RenderWindow), Some(session),
            Case<RenderWindowEvent, RenderWindowEvent.ChannelChanged>(rasm_rhino_event_kind.render_window_channel, static _ => Some(new RenderWindowEvent.ChannelChanged())),
            Case<RenderWindowEvent, RenderWindowEvent.SessionStateChanged>(rasm_rhino_event_kind.render_window_session_state, static _ => Some(new RenderWindowEvent.SessionStateChanged())),
            Case<RenderWindowEvent, RenderWindowEvent.PostEffectProgressed>(rasm_rhino_event_kind.render_window_post_effect_progress, static _ => Some(new RenderWindowEvent.PostEffectProgressed())),
            Case<RenderWindowEvent, RenderWindowEvent.HistogramChanged>(rasm_rhino_event_kind.render_window_histogram, static _ => Some(new RenderWindowEvent.HistogramChanged())),
            Case<RenderWindowEvent, RenderWindowEvent.PostEffectToggled>(rasm_rhino_event_kind.render_window_post_effect_on_off, static _ => Some(new RenderWindowEvent.PostEffectToggled())));

    [SupportedOSPlatform("macos")]
    public static HostQuestion<LayerDeletion, Seq<Layer>> LayerDeletions(bool headless)
        => new(nameof(LayerDeletions), answer => Registered(1UL << (int)rasm_rhino_event_kind.delete_layer_check, headless ? HeadlessEventSources.All : HeadlessEventSources.None, None, nameof(LayerDeletions), observeInline: true, raised =>
            raised.Document.Iter(document => raised.Allow(answer(new LayerDeletion(document, raised.Layers.Choose(index => Optional(document.Layers.FindIndex(index))).Strict(), raised.flag))
                .Map(static layer => layer.Index)))));

    [SupportedOSPlatform("macos")]
    internal static unsafe IO<Unit> Registered(ulong kinds, HeadlessEventSources headless, Option<Guid> subject, string label, bool observeInline, Action<rasm_rhino_event> on)
        => Native.Register(label, on, (session, context, handle) => NativeMethods.rasm_rhino_events_watcher_register(
            session, kinds, (rasm_rhino_headless_flags)headless, Conversions.Unset(subject),
            new rasm_rhino_event_watcher_callbacks { on = &Raised, released = &Native.Released, context = context, observe_inline = observeInline }, handle)).Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rasm_rhino_status Raised(void* context, rasm_rhino_event* raised)
        => Native.Dispatch<Action<rasm_rhino_event>>(context, on => {
            on(*raised);
            return rasm_rhino_status.done;
        });

    // --- [CELLS]

    public static HostEvent<TValue> Changed<TValue>(Atom<TValue> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => On<AtomChangedEvent<TValue>, TValue>(handler => cell.Change += handler, handler => cell.Change -= handler, static handler => value => handler(sender: null, value), label);

    public static HostEvent<TValue> Changed<TValue>(Ref<TValue> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => On<AtomChangedEvent<TValue>, TValue>(handler => cell.Change += handler, handler => cell.Change -= handler, static handler => value => handler(sender: null, value), label);

    // --- [COMBINATION]

    public static HostEvent<TArgs> Merged<TArgs>(params Seq<HostEvent<TArgs>> rows)
        => new(string.Join(" | ", rows.Map(static row => row.Label)), deliver => rows.TraverseM(row => row.Attach(deliver)).As().Map(unit));

    // --- [DOCUMENTS]

    extension<TArgs>(HostEvent<TArgs> row) where TArgs : DocumentEventArgs {
        public DocumentEvent<TArgs> Documents() => new(row.Label, row.Attach, static args => Conversions.Present(args.DocumentSerialNumber));
    }

    extension<TArgs>(HostEvent<TArgs> row) {
        public DocumentEvent<TArgs> Documents(Func<TArgs, uint> serial) => new(row.Label, row.Attach, args => Conversions.Present(serial(args)));

        public DocumentEvent<TArgs> Documents(Func<TArgs, RhinoDoc?> document) => new(row.Label, row.Attach, args => Conversions.Serial(document(args)));
    }

    // --- [FILES]

    public static HostEvent<Either<ErrorEventArgs, FileSystemEventArgs>> Files(DirectoryInfo directory, Seq<string> filters, bool subdirectories)
        => new(directory.FullName, deliver =>
            from watcher in use(() => new FileSystemWatcher(directory.FullName) { NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size, IncludeSubdirectories = subdirectories })
                | @catch(
                    static error => error.HasException<ArgumentException>() || error.HasException<FileNotFoundException>(),
                    error => IO.fail<FileSystemWatcher>(Fault.Of(RhinoReason.Missing, directory.FullName, inner: error)))
            from changed in Merged(
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Changed += h, h => watcher.Changed -= h, static handler => handler.Invoke),
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Created += h, h => watcher.Created -= h, static handler => handler.Invoke),
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Deleted += h, h => watcher.Deleted -= h, static handler => handler.Invoke),
                    On<RenamedEventHandler, FileSystemEventArgs>(h => watcher.Renamed += h, h => watcher.Renamed -= h, static handler => handler.Invoke))
                .Attach(args => deliver(args))
            from failed in On<ErrorEventHandler, ErrorEventArgs>(h => watcher.Error += h, h => watcher.Error -= h, static handler => handler.Invoke)
                .Attach(args => deliver(args))
            from enabled in IO.lift(() => {
                filters.Iter(watcher.Filters.Add);
                watcher.EnableRaisingEvents = true;
            })
            select unit);
}

public static class NamedCallbacks {

    // --- [REGISTRATION]

    private const string HandledEntry = "handled";

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    private static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>> Handlers([UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    public static IO<Unit> Register(string name, Func<NamedParametersEventArgs, IO<Unit>> reply)
        => IO.lift(() => Fault.Unless(!Handlers(owner: null).ContainsKey(name), RhinoReason.Taken, name))
        >> Subscriptions.Inline<NamedParametersEventArgs>(handler => HostUtils.RegisterNamedCallback(name, handler), _ => HostUtils.RemoveNamedCallback(name))
            .Attach(args => reply(args) >> IO.lift(() => args.Set(HandledEntry, value: true)));

    // --- [EXECUTION]

    public static IO<T> Execute<T>(string name, Func<NamedParametersEventArgs, Option<T>> read, params Seq<Action<NamedParametersEventArgs>> entries)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => entries.Iter(entry => entry(args)))
            from executed in Products.Accepted(() => HostUtils.ExecuteNamedCallback(name, args))
            from value in IO.lift(Conversions.Required(read(args)))
            select value).Bracket();

    public static Option<Unit> Handled(NamedParametersEventArgs args)
        => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);
}

public static class Mailboxes {

    // --- [IDLE]

    public static IO<Func<TKey, TValue, IO<Unit>>> Idle<TKey, TValue>(Func<HashMap<TKey, TValue>, IO<Unit>> drain)
        => from scope in IO.env
           from pending in IO.lift(static () => Ref(HashMap<TKey, TValue>()))
           from waiting in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let idle = Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static handler => handler.Invoke)
               .Attach(_ =>
                   from detached in Products.Clear(waiting).Scoped(scope)
                   from taken in pending.Exchange(static _ => [])
                   from drained in unless(taken.IsEmpty, drain(taken)).As()
                   select unit)
           select fun((TKey key, TValue value) =>
               pending.Exchange(held => held.AddOrUpdate(key, value)).Bind(prior => when(prior.IsEmpty, Products.Replace(waiting, idle).Scoped(scope)).As()));
}
