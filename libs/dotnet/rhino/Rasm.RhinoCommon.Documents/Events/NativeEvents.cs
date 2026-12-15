using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AliasChange : uint {
    Added = (uint)rasm_rhino_alias_event.added,
    Deleted = (uint)rasm_rhino_alias_event.deleted,
    Undeleted = (uint)rasm_rhino_alias_event.undeleted,
    Modified = (uint)rasm_rhino_alias_event.modified,
    Sorted = (uint)rasm_rhino_alias_event.sorted,
    Current = (uint)rasm_rhino_alias_event.current,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RaisedEvent(
    rasm_rhino_event_kind Kind, uint DocumentSerial, uint ObjectSerial, Guid Id, Seq<Guid> Ids, Seq<uint> Numbers,
    int Split, string Text, uint Value, uint Previous, int Index, bool Flag) {
    public Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(DocumentSerial));

    public Option<RhinoObject> Object => Found(ObjectSerial);

    public (string First, string Second) Texts => (Text[..Split], Text[Split..]);

    public static Option<RhinoObject> Found(uint serial) => Optional(RhinoObject.FromRuntimeSerialNumber(serial));
}

public closed record EventRow<TEvent>(Type Case) where TEvent : class {
    public sealed record Watched(Type Case, rasm_rhino_event_kind Kind, Func<RaisedEvent, Option<TEvent>> Read) : EventRow<TEvent>(Case);

    public sealed record Hosted(Type Case, HostEvent<TEvent> Source) : EventRow<TEvent>(Case);

    public static EventRow<TEvent> Of<TCase>(rasm_rhino_event_kind kind, Func<RaisedEvent, Option<TCase>> read) where TCase : class, TEvent
        => new Watched(typeof(TCase), kind, raised => read(raised).Map<TEvent>(static found => found));

    public static EventRow<TEvent> Of<TCase>(HostEvent<TCase> source) where TCase : class, TEvent
        => new Hosted(typeof(TCase), source.Choose(static found => Some<TEvent>(found)));

    internal bool Serves(Type wanted) => wanted.IsAssignableFrom(Case) || Case.IsAssignableFrom(wanted);
}

public sealed record EventFamily<TEvent>(string Label, Func<TEvent, Option<uint>> Document, params Seq<EventRow<TEvent>> Rows) where TEvent : class {
    public Option<Guid> Subject { get; init; }

    public unsafe WatchedEvent<TCase> Of<TCase>() where TCase : class, TEvent {
        Seq<EventRow<TEvent>.Watched> watched = Rows.Choose(static row => row switch {
            EventRow<TEvent>.Watched kept when kept.Serves(typeof(TCase)) => Some(kept),
            EventRow<TEvent>.Watched or EventRow<TEvent>.Hosted => Option<EventRow<TEvent>.Watched>.None,
        }).Strict();
        Seq<EventRow<TEvent>.Hosted> hosted = Rows.Choose(static row => row switch {
            EventRow<TEvent>.Hosted kept when kept.Serves(typeof(TCase)) => Some(kept),
            EventRow<TEvent>.Watched or EventRow<TEvent>.Hosted => Option<EventRow<TEvent>.Hosted>.None,
        }).Strict();
        Set<Type> native = toSet(watched.Map(static row => row.Case));
        bool uncovered = !(native - toSet(hosted.Map(static row => row.Case))).IsEmpty;
        ulong kinds = watched.Fold(0UL, static (mask, row) => mask | (1UL << (int)row.Kind));
        return new(Label, (headless, deliver) =>
                from available in IO.lift(static () => Native.Available)
                from managed in Monoid.combine(hosted.Filter(row => !(available && native.Contains(row.Case))).Map(static row => row.Source))
                    .Choose(static raised => Optional(raised as TCase))
                    .Subscribe(deliver)
                from registered in when(!watched.IsEmpty && (available || uncovered), EventWatches.Register(
                    Label,
                    new rasm_rhino_watch { kinds = kinds, subject = Conversions.Unset(Subject), headless = (rasm_rhino_headless_flags)headless, answers = true },
                    raised => watched.Find(row => row.Kind == raised->kind)
                        .Bind(row => row.Read(EventWatches.Read(raised)))
                        .Bind(static found => Optional(found as TCase))
                        .Iter(deliver)
                        .Return(rasm_rhino_status.done))).As()
                select unit,
            Document);
    }
}

public closed record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;

    public static EventFamily<ApplicationEvent> Events { get; } = new(nameof(ApplicationEvent), static _ => Option<uint>.None,
        EventRow<ApplicationEvent>.Of<LazyTimer>(rasm_rhino_event_kind.lazy_timer, static _ => Some(new LazyTimer())),
        EventRow<ApplicationEvent>.Of<ModelessDocumentChanged>(rasm_rhino_event_kind.modeless_user_interface_doc_changed,
            static raised => Some(new ModelessDocumentChanged(raised.Document))),
        EventRow<ApplicationEvent>.Of<TargetDocumentChanged>(rasm_rhino_event_kind.target_doc_changed, static raised => Some(new TargetDocumentChanged(raised.Document))),
        EventRow<ApplicationEvent>.Of<AliasesChanged>(rasm_rhino_event_kind.alias_table, static raised => Some(new AliasesChanged(
            (AliasChange)raised.Value, raised.Index,
            Conversions.Present(raised.Previous is not 0, raised.Texts).Map(texts => new CommandAlias(texts.First, texts.Second, raised.Flag))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class EventWatches {

    // --- [REGISTRATION]

    internal static IO<Unit> Register(string label, rasm_rhino_watch watch, NativeEntry<rasm_rhino_event> receive)
        => unitIO.Bind(_ => Native.Available ? Registered(label, watch, receive) : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, label)));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Registered(string label, rasm_rhino_watch watch, NativeEntry<rasm_rhino_event> receive)
        => Native.Register(label, receive, (session, context, handle) => {
            rasm_rhino_watch held = watch;
            return DocumentNative.rasm_rhino_watch_register(session, &held, new() { on = &Raised, released = &Native.Released, context = context }, handle);
        }).Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rasm_rhino_status Raised(void* context, rasm_rhino_event* raised) => Native.Dispatch<NativeEntry<rasm_rhino_event>>(context, receive => receive(raised));

    // --- [READS]

    internal static RaisedEvent Read(rasm_rhino_event* raised)
        => new(
            raised->kind, raised->document, raised->serial, raised->id,
            [.. new ReadOnlySpan<Guid>(raised->ids, checked((int)raised->id_count))],
            [.. new ReadOnlySpan<uint>(raised->numbers, checked((int)raised->number_count))],
            checked((int)raised->split), Native.Text(raised->text), raised->value, raised->previous, raised->index, raised->flag);
}
