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

namespace Rasm.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MouseEventKind { Move = 0, EndMove = 1, Down = 2, EndDown = 3, Up = 4, EndUp = 5, DoubleClick = 6, Enter = 7, Hover = 8, Leave = 9 }

// --- [MODELS] --------------------------------------------------------------------------

public record HostEvent<TArgs>(string Label, Func<Func<TArgs, IO<Unit>>, IO<Unit>> Attach) {
    public HostEvent<TValue> Choose<TValue>(Func<TArgs, Option<TValue>> choose) =>
        new(Label, deliver => Attach(args => IO.lift(() => choose(args)).Bind(chosen => chosen.Match(deliver, static () => IO.pure(unit)))));

    public HostEvent<TArgs> DistinctUntilChanged<TKey, TMark>(Func<TArgs, TKey> key, Func<TArgs, TMark> mark) where TKey : notnull =>
        new(Label, deliver =>
            from marks in IO.lift(static () => Ref(HashMap<TKey, TMark>()))
            from attached in Attach(args =>
                from repeat in atomicIO(() => {
                    HashMap<TKey, TMark> seen = marks.Value;
                    TKey raised = key(args);
                    TMark marked = mark(args);
                    marks.Value = seen.AddOrUpdate(raised, marked);
                    return seen.Find(raised) == Some(marked);
                })
                from delivered in unless(repeat, deliver(args)).As()
                select unit)
            select attached);

    public HostEvent<Seq<TArgs>> Debounced(Duration quiet, TimeProvider clock) =>
        new(Label, deliver =>
            from debouncer in use(() => new Debouncer<TArgs>(clock, quiet, deliver))
            from attached in Attach(debouncer.Post)
            select attached);
}

public sealed record DocumentEvent<TArgs>(string Label, Func<Func<TArgs, IO<Unit>>, IO<Unit>> Attach, Func<TArgs, Option<uint>> Serial)
    : HostEvent<TArgs>(Label, Attach) {

    public HostEvent<TArgs> In(uint serial) => Choose(args => Conversions.Present(Serial(args) == Some(serial), args));
}

[SupportedOSPlatform("macos27.0")]
public sealed record EventFamily<TEvent> : HostEvent<TEvent> {
    internal EventFamily(string label, Option<Guid> subject, Seq<EventRow<TEvent>> rows)
        : base(label, deliver => rows.TraverseM(row => Subscriptions.Registered(row.Kind, Subscriptions.Headless, subject, label, raised => row.Decode(raised).Match(deliver, static () => IO.pure(unit))))
            .As()
            .Map(static _ => unit)) =>
        (Subject, Rows) = (subject, rows);

    private Option<Guid> Subject { get; }

    private Seq<EventRow<TEvent>> Rows { get; }

    public HostEvent<TCase> Of<TCase>() where TCase : TEvent =>
        new EventFamily<TEvent>(Label, Subject, Rows.Filter(static row => row.Case == typeof(TCase))).Choose<TCase>(static raised => raised is TCase found ? Some(found) : None);

    internal EventFamily<TEvent> On<TCase>(RasmRhinoEventKind kind, Func<RasmRhinoEvent, Option<TCase>> decode) where TCase : TEvent =>
        new(Label, Subject, Rows.Add(new EventRow<TEvent>(kind, typeof(TCase), raised => decode(raised).Map(static found => (TEvent)found))));
}

public sealed record HostQuestion<TArgs, TAnswer>(string Label, Func<Func<TArgs, IO<TAnswer>>, IO<Unit>> Attach);

[SmartEnum]
public sealed partial class AliasChange {
    public static readonly AliasChange Added = new(RasmRhinoAliasEvent.Added);
    public static readonly AliasChange Deleted = new(RasmRhinoAliasEvent.Deleted);
    public static readonly AliasChange Undeleted = new(RasmRhinoAliasEvent.Undeleted);
    public static readonly AliasChange Modified = new(RasmRhinoAliasEvent.Modified);
    public static readonly AliasChange Sorted = new(RasmRhinoAliasEvent.Sorted);
    public static readonly AliasChange Current = new(RasmRhinoAliasEvent.Current);

    internal RasmRhinoAliasEvent Lowered { get; }
}

[SmartEnum]
public sealed partial class RenderSetting {
    public static readonly RenderSetting Dithering = new(RasmRhinoRenderingInfo.Dithering);
    public static readonly RenderSetting CustomReflectiveEnvironment = new(RasmRhinoRenderingInfo.CustomReflectiveEnvironment);
    public static readonly RenderSetting RhinoSettings = new(RasmRhinoRenderingInfo.RhinoSettings);
    public static readonly RenderSetting RenderChannels = new(RasmRhinoRenderingInfo.RenderChannels);
    public static readonly RenderSetting SafeFrame = new(RasmRhinoRenderingInfo.SafeFrame);
    public static readonly RenderSetting GroundPlane = new(RasmRhinoRenderingInfo.GroundPlane);
    public static readonly RenderSetting Skylight = new(RasmRhinoRenderingInfo.Skylight);
    public static readonly RenderSetting Sun = new(RasmRhinoRenderingInfo.Sun);
    public static readonly RenderSetting BackgroundEnvironment = new(RasmRhinoRenderingInfo.BackgroundEnvironment);
    public static readonly RenderSetting CustomSkylightEnvironment = new(RasmRhinoRenderingInfo.CustomSkylightEnvironment);
    public static readonly RenderSetting GammaLinearWorkflow = new(RasmRhinoRenderingInfo.GammaLinearWorkflow);
    public static readonly RenderSetting PostEffects = new(RasmRhinoRenderingInfo.PostEffects);

    internal RasmRhinoRenderingInfo Lowered { get; }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ObjectEvent {
    public sealed record MeshUpdated(RhinoObject Owner, MeshType Mesh) : ObjectEvent;

    public sealed record Replaced(Option<RhinoObject> Deleted, RhinoObject Added) : ObjectEvent;

    public sealed record SelectionChanged(Seq<RhinoObject> Selected, Seq<RhinoObject> Deselected) : ObjectEvent;

    public sealed record UserDataTransformed(RhinoObject Owner) : ObjectEvent;

    public sealed record TextureMappingModified(RhinoObject Owner) : ObjectEvent;

    public sealed record CustomRenderMeshesChanged(RhinoDoc Document, Option<RhinoObject> Owner, bool Whole) : ObjectEvent;

    public sealed record DecalChanged(RhinoObject Owner, Option<uint> Crc, Option<uint> Previous) : ObjectEvent;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ViewEvent {
    public sealed record DisplayModeSettingsChanged(Guid Mode) : ViewEvent;

    public sealed record BeforePostReadViewUpdate(RhinoDoc Document, bool Merge) : ViewEvent;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RuiFileEvent {
    public sealed record Opened(Guid File) : RuiFileEvent;

    public sealed record Closed(Guid File) : RuiFileEvent;

    public sealed record MacroAdded(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroDeleted(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroModified(Guid File, Guid Macro) : RuiFileEvent;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ContentEvent {
    public sealed record Renaming(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record NotesChanging(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record NotesChanged(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record TagsChanging(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record TagsChanged(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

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

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderingEvent {
    public sealed record SettingsChanged(RhinoDoc Document, RenderSetting Setting) : RenderingEvent;

    public sealed record PostEffectSettingsChanged(RhinoDoc Document) : RenderingEvent;

    public sealed record RhinoSettingsChanged(RhinoDoc Document) : RenderingEvent;

    public sealed record Finished(Guid Session, Option<RhinoDoc> Document, bool Succeeded) : RenderingEvent;

    public sealed record EngineStateChanged(bool Busy) : RenderingEvent;

    public sealed record BakingCompleted : RenderingEvent;

    public sealed record PostEffectParameterChanged : RenderingEvent;

    public sealed record TextureMappingsChanged(RhinoDoc Document, Guid Mapping) : RenderingEvent;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderWindowEvent {
    public sealed record ChannelChanged : RenderWindowEvent;

    public sealed record SessionStateChanged : RenderWindowEvent;

    public sealed record PostEffectProgressed : RenderWindowEvent;

    public sealed record HistogramChanged : RenderWindowEvent;

    public sealed record PostEffectToggled : RenderWindowEvent;
}

public sealed record LayerDeletion(RhinoDoc Document, Seq<Layer> Layers, bool Quiet);

public sealed record MouseEvent(MouseEventKind Kind, MouseCallbackEventArgs Args);

internal sealed record EventRow<TEvent>(RasmRhinoEventKind Kind, Type Case, Func<RasmRhinoEvent, Option<TEvent>> Decode);

internal sealed record Pending<A>(long Since, Seq<A> Changes);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Debouncer<A> : IDisposable {

    // --- [STATE]

    private readonly Ref<Option<Pending<A>>> held = Ref(Option<Pending<A>>.None);
    private readonly TimeProvider clock;
    private readonly TimeSpan quiet;
    private readonly ITimer timer;

    public Debouncer(TimeProvider clock, Duration quiet, Func<Seq<A>, IO<Unit>> deliver) =>
        (this.clock, this.quiet, timer) = (clock, quiet.ToTimeSpan(), clock.CreateTimer(_ => Session.Run(Tick(deliver)), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan));

    // --- [POSTING]

    public IO<Unit> Post(A change) =>
        from since in IO.lift(clock.GetTimestamp)
        from posted in atomicIO(() => held.Swap(pending => Some(new Pending<A>(since, pending.ToSeq().Bind(static batch => batch.Changes).Add(change)))))
        from armed in IO.lift(() => timer.Change(quiet, Timeout.InfiniteTimeSpan))
        select unit;

    public void Dispose() => timer.Dispose();

    private IO<Unit> Tick(Func<Seq<A>, IO<Unit>> deliver) =>
        from now in IO.lift(clock.GetTimestamp)
        from prior in atomicIO(() => {
            Option<Pending<A>> pending = held.Value;
            held.Value = pending.Filter(batch => clock.GetElapsedTime(batch.Since, now) < quiet);
            return pending;
        })
        from fired in prior.Traverse(batch => clock.GetElapsedTime(batch.Since, now) switch {
            var elapsed when elapsed >= quiet => deliver(batch.Changes),
            var elapsed => IO.lift(() => timer.Change(quiet - elapsed, Timeout.InfiniteTimeSpan)).Map(unit),
        }).As()
        select unit;
}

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

    extension(RasmRhinoEvent raised) {
        public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(raised.document));

        public Option<RhinoObject> Object => Found(raised.serial);

        public Seq<uint> Serials => [.. new ReadOnlySpan<uint>(raised.numbers, (int)raised.number_count)];

        public Seq<Guid> Ids => [.. new ReadOnlySpan<Guid>(raised.ids, (int)raised.id_count)];

        public int Split => (int)raised.split;

        public Seq<string> Texts => [.. new ReadOnlySpan<char>(raised.text, (int)raised.text_count).ToString().Split('\0')];

        public Seq<int> Layers => [.. new ReadOnlySpan<int>(raised.layers, (int)raised.layer_count)];

        public RenderContentKind ContentKind =>
            (RasmRhinoContentKind)raised.value switch {
                RasmRhinoContentKind.Unset => RenderContentKind.None,
                RasmRhinoContentKind.Material => RenderContentKind.Material,
                RasmRhinoContentKind.Environment => RenderContentKind.Environment,
                RasmRhinoContentKind.Texture => RenderContentKind.Texture,
            };

        // --- [ANSWERS]

        public Unit Allow(Seq<int> allowed) {
            ReadOnlySpan<int> kept = allowed.AsSpan();
            foreach (ref int layer in new Span<int>(raised.layers, (int)raised.layer_count))
                layer = kept.Contains(layer) ? layer : -1;
            return unit;
        }
    }

    public static Option<RhinoObject> Found(uint serial) => Optional(RhinoObject.FromRuntimeSerialNumber(serial));
}

public static class Subscriptions {

    // --- [HOSTS]

    public static HostEvent<TArgs> On<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "") =>
        On<EventHandler<TArgs>, TArgs>(add, remove, static handler => handler, label);

    public static HostEvent<TArgs> On<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<EventHandler<TArgs>, THandler> adapt, [CallerArgumentExpression(nameof(add))] string label = "")
        where THandler : Delegate =>
        new(label, deliver => Attached(add, remove, adapt((_, args) => Session.Start(IO.pure(args).Bind(deliver), label))));

    public static HostEvent<TArgs> Inline<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "") =>
        Inline<EventHandler<TArgs>, TArgs>(add, remove, static handler => handler, label);

    public static HostEvent<TArgs> Inline<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<EventHandler<TArgs>, THandler> adapt, [CallerArgumentExpression(nameof(add))] string label = "")
        where THandler : Delegate =>
        new(label, deliver => Attached(add, remove, adapt((_, args) => Session.Run(IO.pure(args).Bind(deliver), label))));

    public static HostEvent<TArgs> Watched<TArgs>(Action<EventWatcher, EventHandler<TArgs>> add, [CallerArgumentExpression(nameof(add))] string label = "") =>
        new(label, deliver =>
            from watcher in use(static () => new EventWatcher(includeHeadlessDocuments: true))
            from added in IO.lift(() => add(watcher, (_, args) => Session.Start(IO.pure(args).Bind(deliver), label)))
            select unit);

    public static DocumentEvent<MouseEvent> Mouse =>
        new(
            nameof(Mouse),
            static deliver => use(() => new MouseHook(raised => Session.Run(deliver(raised))) { Enabled = true }, static hook => hook.Enabled = false).Map(unit),
            static raised => Conversions.Serial(raised.Args.View.Document));

    private static IO<Unit> Attached<THandler>(Action<THandler> add, Action<THandler> remove, THandler handler) where THandler : Delegate =>
        use(() => {
            add(handler);
            return handler;
        }, remove).Map(unit);

    // --- [FAMILIES]

    internal const RasmRhinoHeadlessFlagBits Headless = RasmRhinoHeadlessFlagBits.Documents | RasmRhinoHeadlessFlagBits.Application;

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<ObjectEvent> Objects =>
        new EventFamily<ObjectEvent>(nameof(Objects), None, [])
            .On(RasmRhinoEventKind.UpdateObjectMesh, static raised => from owner in raised.Object select new ObjectEvent.MeshUpdated(owner, (MeshType)raised.value))
            .On(RasmRhinoEventKind.ObjectReplaced, static raised => from added in raised.Object select new ObjectEvent.Replaced(EventFields.Found(raised.previous), added))
            .On(RasmRhinoEventKind.ChangeObjectSelectState, static raised =>
                Some(new ObjectEvent.SelectionChanged(raised.Serials.Take(raised.Split).Choose(EventFields.Found), raised.Serials.Skip(raised.Split).Choose(EventFields.Found))))
            .On(RasmRhinoEventKind.UserDataTransformed, static raised => from owner in raised.Object select new ObjectEvent.UserDataTransformed(owner))
            .On(RasmRhinoEventKind.ModifyObjectTextureMapping, static raised => from owner in raised.Object select new ObjectEvent.TextureMappingModified(owner))
            .On(RasmRhinoEventKind.CustomRenderMeshesChanged, static raised =>
                from document in raised.Document
                select new ObjectEvent.CustomRenderMeshesChanged(document, raised.Object, (RasmRhinoRenderMeshChange)raised.value is RasmRhinoRenderMeshChange.WholeDocument))
            .On(RasmRhinoEventKind.DecalChanged, static raised =>
                from owner in raised.Object select new ObjectEvent.DecalChanged(owner, Conversions.Present(raised.value), Conversions.Present(raised.previous)));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<ViewEvent> Views =>
        new EventFamily<ViewEvent>(nameof(Views), None, [])
            .On(RasmRhinoEventKind.DisplayModeSettingsChanged, static raised => Some(new ViewEvent.DisplayModeSettingsChanged(raised.id)))
            .On(RasmRhinoEventKind.BeforePostReadViewUpdate, static raised => from document in raised.Document select new ViewEvent.BeforePostReadViewUpdate(document, raised.flag is not 0));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<RuiFileEvent> RuiFiles =>
        new EventFamily<RuiFileEvent>(nameof(RuiFiles), None, [])
            .On(RasmRhinoEventKind.UiFileOpen, static raised => Some(new RuiFileEvent.Opened(raised.id)))
            .On(RasmRhinoEventKind.UiFileClosed, static raised => Some(new RuiFileEvent.Closed(raised.id)))
            .On(RasmRhinoEventKind.UiFileMacroNew, static raised => from macro in raised.Ids.Head select new RuiFileEvent.MacroAdded(raised.id, macro))
            .On(RasmRhinoEventKind.UiFileMacroDelete, static raised => from macro in raised.Ids.Head select new RuiFileEvent.MacroDeleted(raised.id, macro))
            .On(RasmRhinoEventKind.UiFileMacroModified, static raised => from macro in raised.Ids.Head select new RuiFileEvent.MacroModified(raised.id, macro));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<ApplicationEvent> Application =>
        new EventFamily<ApplicationEvent>(nameof(Application), None, [])
            .On(RasmRhinoEventKind.LazyTimer, static _ => Some(new ApplicationEvent.LazyTimer()))
            .On(RasmRhinoEventKind.ModelessUserInterfaceDocChanged, static raised => Some(new ApplicationEvent.ModelessDocumentChanged(raised.Document)))
            .On(RasmRhinoEventKind.TargetDocChanged, static raised => Some(new ApplicationEvent.TargetDocumentChanged(raised.Document)))
            .On(RasmRhinoEventKind.AliasTable, static raised =>
                from change in toSeq(AliasChange.Items).Find(item => item.Lowered == (RasmRhinoAliasEvent)raised.value)
                select new ApplicationEvent.AliasesChanged(change, raised.index, raised.Texts is [var name, var macro] ? Some(new CommandAlias(name, macro, raised.flag is not 0)) : None));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<ContentEvent> Contents =>
        new EventFamily<ContentEvent>(nameof(Contents), None, [])
            .On(RasmRhinoEventKind.ContentRenaming, static raised => Some(new ContentEvent.Renaming(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentNotesChanging, static raised => Some(new ContentEvent.NotesChanging(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentNotesChanged, static raised => Some(new ContentEvent.NotesChanged(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentTagsChanging, static raised => Some(new ContentEvent.TagsChanging(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentTagsChanged, static raised => Some(new ContentEvent.TagsChanged(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentSelection, static raised => Some(new ContentEvent.Selected(raised.Ids.Take(raised.Split), raised.Ids.Skip(raised.Split), raised.id)))
            .On(RasmRhinoEventKind.ContentAutoDeletion, static raised => from document in raised.Document select new ContentEvent.AutoDeletion(raised.id, document, raised.flag is not 0))
            .On(RasmRhinoEventKind.ContentAddedByUser, static raised => from document in raised.Document select new ContentEvent.AddedByUser(raised.Ids, document, raised.flag is not 0))
            .On(RasmRhinoEventKind.ContentFilterChanged, static raised => from document in raised.Document select new ContentEvent.FilterChanged(document, raised.Ids))
            .On(RasmRhinoEventKind.ContentBlossomBegin, static raised => Some(new ContentEvent.BlossomBegan(raised.id, raised.Document)))
            .On(RasmRhinoEventKind.ContentBlossomEnd, static raised => Some(new ContentEvent.BlossomEnded(Conversions.Present(raised.id), raised.Document)))
            .On(RasmRhinoEventKind.ContentGroupIdChanged, static raised =>
                raised.Ids is [var grouped, var previous] ? Some(new ContentEvent.GroupChanged(raised.id, raised.Document, grouped, previous)) : None)
            .On(RasmRhinoEventKind.FactoryAdded, static raised => Some(new ContentEvent.FactoryAdded(raised.id, raised.ContentKind)))
            .On(RasmRhinoEventKind.AllFactoriesAdded, static _ => Some(new ContentEvent.FactoriesAdded()))
            .On(RasmRhinoEventKind.FactoryDeleting, static raised => Some(new ContentEvent.FactoryDeleting(raised.id, raised.ContentKind)))
            .On(RasmRhinoEventKind.FactoryDeleted, static raised => Some(new ContentEvent.FactoryDeleted(raised.ContentKind)))
            .On(RasmRhinoEventKind.DisplayUpdateBegin, static _ => Some(new ContentEvent.DisplayUpdateBegan()))
            .On(RasmRhinoEventKind.DisplayUpdateEnded, static _ => Some(new ContentEvent.DisplayUpdateEnded()));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<RenderingEvent> Rendering =>
        new EventFamily<RenderingEvent>(nameof(Rendering), None, [])
            .On(RasmRhinoEventKind.RenderingSettingsChanged, static raised =>
                from document in raised.Document
                from setting in toSeq(RenderSetting.Items).Find(item => item.Lowered == (RasmRhinoRenderingInfo)raised.value)
                select new RenderingEvent.SettingsChanged(document, setting))
            .On(RasmRhinoEventKind.PostEffectSettingsChanged, static raised => from document in raised.Document select new RenderingEvent.PostEffectSettingsChanged(document))
            .On(RasmRhinoEventKind.RhinoSettingsChanged, static raised => from document in raised.Document select new RenderingEvent.RhinoSettingsChanged(document))
            .On(RasmRhinoEventKind.RenderingFinished, static raised => Some(new RenderingEvent.Finished(raised.id, raised.Document, raised.flag is not 0)))
            .On(RasmRhinoEventKind.RenderEngineStateChanged, static raised => Some(new RenderingEvent.EngineStateChanged(raised.flag is not 0)))
            .On(RasmRhinoEventKind.AsynchronousBakingCompleted, static _ => Some(new RenderingEvent.BakingCompleted()))
            .On(RasmRhinoEventKind.PostEffectParamChanged, static _ => Some(new RenderingEvent.PostEffectParameterChanged()))
            .On(RasmRhinoEventKind.TextureMappingTable, static raised => from document in raised.Document select new RenderingEvent.TextureMappingsChanged(document, raised.id));

    [SupportedOSPlatform("macos27.0")]
    public static EventFamily<RenderWindowEvent> RenderWindow(Guid session) =>
        new EventFamily<RenderWindowEvent>(nameof(RenderWindow), Some(session), [])
            .On(RasmRhinoEventKind.RenderWindowChannel, static _ => Some(new RenderWindowEvent.ChannelChanged()))
            .On(RasmRhinoEventKind.RenderWindowSessionState, static _ => Some(new RenderWindowEvent.SessionStateChanged()))
            .On(RasmRhinoEventKind.RenderWindowPostEffectProgress, static _ => Some(new RenderWindowEvent.PostEffectProgressed()))
            .On(RasmRhinoEventKind.RenderWindowHistogram, static _ => Some(new RenderWindowEvent.HistogramChanged()))
            .On(RasmRhinoEventKind.RenderWindowPostEffectOnOff, static _ => Some(new RenderWindowEvent.PostEffectToggled()));

    [SupportedOSPlatform("macos27.0")]
    public static HostQuestion<LayerDeletion, Seq<Layer>> LayerDeletions(bool headless) =>
        new(nameof(LayerDeletions), answer => Registered(RasmRhinoEventKind.DeleteLayerCheck, headless ? Headless : default, None, nameof(LayerDeletions), raised =>
            raised.Document.Match(
                document => answer(new LayerDeletion(document, raised.Layers.Choose(index => Optional(document.Layers.FindIndex(index))), raised.flag is not 0))
                    .Map(allowed => raised.Allow(allowed.Map(static layer => layer.Index))),
                static () => IO.pure(unit))));

    [SupportedOSPlatform("macos27.0")]
    internal static unsafe IO<Unit> Registered(RasmRhinoEventKind kind, RasmRhinoHeadlessFlagBits headless, Option<Guid> subject, string label, Func<RasmRhinoEvent, IO<Unit>> on) =>
        Native.Register(label, on, (session, context, handle) => NativeMethods.rasm_rhino_events_watcher_register(
            session, kind, headless, Conversions.Unset(subject), new RasmRhinoEventWatcherCallbacks { on = &Raised, released = &Native.Released, context = context }, handle)).Map(static _ => unit);

    [SupportedOSPlatform("macos27.0")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe RasmRhinoStatus Raised(void* context, RasmRhinoEvent* raised) =>
        Native.Dispatch<Func<RasmRhinoEvent, IO<Unit>>>(context, on => on(*raised).Map(static _ => RasmRhinoStatus.Done));

    // --- [CELLS]

    public static HostEvent<TValue> Changed<TValue>(Atom<TValue> cell, [CallerArgumentExpression(nameof(cell))] string label = "") =>
        On<AtomChangedEvent<TValue>, TValue>(handler => cell.Change += handler, handler => cell.Change -= handler, static handler => value => handler(sender: null, value), label);

    public static HostEvent<TValue> Changed<TValue>(Ref<TValue> cell, [CallerArgumentExpression(nameof(cell))] string label = "") =>
        On<AtomChangedEvent<TValue>, TValue>(handler => cell.Change += handler, handler => cell.Change -= handler, static handler => value => handler(sender: null, value), label);

    // --- [COMBINATION]

    public static HostEvent<TArgs> Merged<TArgs>(params Seq<HostEvent<TArgs>> rows) =>
        new(string.Join(" | ", rows.Map(static row => row.Label)), deliver => rows.TraverseM(row => row.Attach(deliver)).As().Map(unit));

    // --- [DOCUMENTS]

    extension<TArgs>(HostEvent<TArgs> row) where TArgs : DocumentEventArgs {
        public DocumentEvent<TArgs> Documents() => new(row.Label, row.Attach, static args => Conversions.Present(args.DocumentSerialNumber));
    }

    extension<TArgs>(HostEvent<TArgs> row) {
        public DocumentEvent<TArgs> Documents(Func<TArgs, uint> serial) => new(row.Label, row.Attach, args => Conversions.Present(serial(args)));

        public DocumentEvent<TArgs> Documents(Func<TArgs, RhinoDoc?> document) => new(row.Label, row.Attach, args => Conversions.Serial(document(args)));
    }

    // --- [FILES]

    public static HostEvent<Either<ErrorEventArgs, FileSystemEventArgs>> Files(DirectoryInfo directory, Seq<string> filters, bool subdirectories) =>
        new(directory.FullName, deliver =>
            from watcher in use(() => new FileSystemWatcher(directory.FullName) { NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size, IncludeSubdirectories = subdirectories })
                | @catch(
                    static error => error.HasException<ArgumentException>() || error.HasException<FileNotFoundException>(),
                    error => IO.fail<FileSystemWatcher>(Fault.Of(RhinoReason.Missing, directory.FullName, inner: error)))
            from changed in Seq(
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Changed += h, h => watcher.Changed -= h, static handler => handler.Invoke),
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Created += h, h => watcher.Created -= h, static handler => handler.Invoke),
                    On<FileSystemEventHandler, FileSystemEventArgs>(h => watcher.Deleted += h, h => watcher.Deleted -= h, static handler => handler.Invoke),
                    On<RenamedEventHandler, FileSystemEventArgs>(h => watcher.Renamed += h, h => watcher.Renamed -= h, static handler => handler.Invoke))
                .TraverseM(row => row.Attach(args => deliver(Right(args)))).As()
            from failed in On<ErrorEventHandler, ErrorEventArgs>(h => watcher.Error += h, h => watcher.Error -= h, static handler => handler.Invoke)
                .Attach(args => deliver(Left(args)))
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

    public static IO<Unit> Register(string name, Func<NamedParametersEventArgs, IO<Unit>> reply) =>
        IO.lift(() => Fault.Unless(!Handlers(owner: null).ContainsKey(name), RhinoReason.Taken, name))
        >> Subscriptions.Inline<NamedParametersEventArgs>(handler => HostUtils.RegisterNamedCallback(name, handler), _ => HostUtils.RemoveNamedCallback(name))
            .Attach(args => reply(args) >> IO.lift(() => args.Set(HandledEntry, value: true)));

    // --- [EXECUTION]

    public static IO<T> Execute<T>(string name, Func<NamedParametersEventArgs, Option<T>> read, params Seq<Action<NamedParametersEventArgs>> entries) =>
        (from args in use(static () => new NamedParametersEventArgs())
         from entered in IO.lift(() => entries.Iter(entry => entry(args)))
         from executed in Products.Accepted(() => HostUtils.ExecuteNamedCallback(name, args))
         from value in IO.lift(Conversions.Required(read(args)))
         select value).Bracket();

    public static Option<Unit> Handled(NamedParametersEventArgs args) =>
        Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);
}

public static class Mailboxes {

    // --- [IDLE]

    public static IO<Func<TKey, TValue, IO<Unit>>> Idle<TKey, TValue>(Func<HashMap<TKey, TValue>, IO<Unit>> drain) =>
        from scope in IO.env
        from pending in IO.lift(static () => Ref(HashMap<TKey, TValue>()))
        from waiting in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
        let idle = Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static handler => handler.Invoke)
            .Attach(_ =>
                from detached in Products.Clear(waiting).Scoped(scope)
                from taken in atomicIO(() => {
                    HashMap<TKey, TValue> batch = pending.Value;
                    pending.Value = [];
                    return batch;
                })
                from drained in unless(taken.IsEmpty, drain(taken)).As()
                select unit)
        select fun((TKey key, TValue value) =>
            atomicIO(() => {
                bool first = pending.Value.IsEmpty;
                pending.Value = pending.Value.AddOrUpdate(key, value);
                return first;
            }).Bind(first => when(first, Products.Replace(waiting, idle).Scoped(scope)).As()));

    // --- [QUEUE]

    public static IO<Func<TItem, IO<Unit>>> Queued<TItem>(Buffer<TItem> buffer, Func<TItem, IO<Unit>> consume, Func<Error, IO<Unit>> failed) =>
        from conduit in use(IO.lift(() => Conduit.make(buffer)), static open => open.Complete())
        from forked in conduit.Reduce(unit, (_, item) => IO.pure(item).Bind(consume).Catch(failed).As().Map(Reduced.Continue))
            .Finally(conduit.Complete()).Fork()
        select fun((TItem item) => conduit.Post(item) | @catch(Errors.SinkFull, failed));
}
