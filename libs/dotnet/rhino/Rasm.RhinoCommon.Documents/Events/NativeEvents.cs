using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AliasChange {
    Added = (int)rhino_alias_event.added,
    Deleted = (int)rhino_alias_event.deleted,
    Undeleted = (int)rhino_alias_event.undeleted,
    Modified = (int)rhino_alias_event.modified,
    Sorted = (int)rhino_alias_event.sorted,
    Current = (int)rhino_alias_event.current,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RaisedEvent(
    rhino_event_kind Kind, uint DocumentSerial, uint ObjectSerial, Guid Id, Seq<Guid> Ids, Seq<uint> Numbers,
    int Split, string Text, uint Value, uint Previous, int Index, bool Flag) {
    public Option<RhinoDoc> Document => Conversions.Present(DocumentSerial).Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)));

    public Option<RhinoObject> Object => Found(ObjectSerial);

    public (string First, string Second) Texts => (Text[..Split], Text[Split..]);

    public static Option<RhinoObject> Found(uint serial) => Conversions.Present(serial).Bind(static id => Optional(RhinoObject.FromRuntimeSerialNumber(id)));
}

public closed record EventRow<TEvent>(Type Case) where TEvent : class {
    public sealed record Watched(Type Case, rhino_event_kind Kind, Func<RaisedEvent, Option<TEvent>> Read) : EventRow<TEvent>(Case) {
        public Option<HostEvent<TEvent>> Fallback { get; init; }
    }

    public sealed record Hosted(Type Case, HostEvent<TEvent> Source) : EventRow<TEvent>(Case);
}

public static class EventRow {
    public static EventRow<TEvent>.Watched Of<TEvent, TCase>(rhino_event_kind kind, Func<RaisedEvent, Option<TCase>> read) where TEvent : class where TCase : class, TEvent
        => new(typeof(TCase), kind, raised => read(raised).Map<TEvent>(static found => found));

    public static EventRow<TEvent> Of<TEvent, TCase>(HostEvent<TCase> source) where TEvent : class where TCase : class, TEvent
        => new EventRow<TEvent>.Hosted(typeof(TCase), source.Choose(static found => Some<TEvent>(found)));
}

public sealed record EventFamily<TEvent>(string Label, Func<TEvent, Option<uint>> Document, params Seq<EventRow<TEvent>> Rows) where TEvent : class {
    public Option<Guid> Subject { get; init; }

    public Option<bool> Inline { get; init; }

    public unsafe WatchedEvent<TCase> Of<TCase>() where TCase : class, TEvent {
        Type wanted = typeof(TCase);
        Seq<EventRow<TEvent>> selected = Rows.Filter(row => wanted.IsAssignableFrom(row.Case) || row.Case.IsAssignableFrom(wanted)).Strict();
        Seq<EventRow<TEvent>.Hosted> hosted = toSeq(selected.OfType<EventRow<TEvent>.Hosted>()).Strict();
        Seq<EventRow<TEvent>.Watched> watched = toSeq(selected.OfType<EventRow<TEvent>.Watched>()).Strict();
        HashSet<Type> nativeOnly = toHashSet(watched.Filter(static row => row.Fallback.IsNone).Map(static row => row.Case));
        bool covered = nativeOnly.IsSubsetOf(hosted.Map(static row => row.Case));
        ILookup<rhino_event_kind, Func<RaisedEvent, Option<TEvent>>> readers = watched.ToLookup(static row => row.Kind, static row => row.Read);
        ulong kinds = watched.Fold(0UL, static (mask, row) => mask | (1UL << (int)row.Kind));
        bool answers = Inline.IfNone((kinds & EventWatches.InlineCallbackKinds) is not 0UL);
        HostEvent<TEvent> independent = Monoid.combine(hosted.Map(static row => row.Source));
        HostEvent<TEvent> managed = independent + Monoid.combine(watched.Choose(static row => row.Fallback));

        IO<Unit> Subscribe(HostEvent<TEvent> source, HeadlessSources headless, Action<TCase> deliver)
            => source.Choose(raised => Optional(raised as TCase).Filter(held =>
                (headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless)
                && (headless.HasFlag(HeadlessSources.Documents)
                    || !Document(held).Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Exists(static doc => doc.IsHeadless))))
                .Subscribe(deliver);

        return new(Label, (headless, deliver) => IO.lift(static () => Native.Available).Bind(available => available switch {
            false when !covered => IO.fail<Unit>(Native.Unavailable),
            false => Subscribe(managed, headless, deliver),
            true when watched.IsEmpty => Subscribe(independent, headless, deliver),
            true => Scopes.Attached(EventWatches.Register(
                Label, new rhino_watch { kinds = kinds, subject = Conversions.Unset(Subject), headless = (rhino_headless_flags)headless, answers = answers },
                raised => {
                    RaisedEvent copy = EventWatches.Read(raised);
                    return toSeq(readers[copy.Kind]).Choose(read => read(copy).Bind(static found => Optional(found as TCase)))
                        .Iter(deliver).Return(rhino_status.done);
                }) >> Subscribe(independent, headless, deliver)),
        }), Document);
    }
}

public closed record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;

    public static EventFamily<ApplicationEvent> Events { get; } = new(nameof(ApplicationEvent), static _ => Option<uint>.None,
        EventRow.Of<ApplicationEvent, LazyTimer>(rhino_event_kind.lazy_timer, static _ => Some(new LazyTimer())),
        EventRow.Of<ApplicationEvent, ModelessDocumentChanged>(rhino_event_kind.modeless_user_interface_doc_changed,
            static raised => Some(new ModelessDocumentChanged(raised.Document))),
        EventRow.Of<ApplicationEvent, TargetDocumentChanged>(rhino_event_kind.target_doc_changed, static raised => Some(new TargetDocumentChanged(raised.Document))),
        EventRow.Of<ApplicationEvent, AliasesChanged>(rhino_event_kind.alias_table, static raised => Some(new AliasesChanged(
            (AliasChange)raised.Value, raised.Index,
            Conversions.Present(raised.Previous is not 0, raised.Texts).Map(texts => new CommandAlias(texts.First, texts.Second, raised.Flag))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class EventWatches {

    internal const ulong InlineCallbackKinds =
        (1UL << (int)rhino_event_kind.delete_layer_check)
        | (1UL << (int)rhino_event_kind.before_post_read_view_update)
        | (1UL << (int)rhino_event_kind.display_update_begin)
        | (1UL << (int)rhino_event_kind.display_update_ended)
        | (1UL << (int)rhino_event_kind.content_blossom_begin)
        | (1UL << (int)rhino_event_kind.content_blossom_end)
        | (1UL << (int)rhino_event_kind.factory_deleting)
        | (1UL << (int)rhino_event_kind.factory_deleted);

    // --- [REGISTRATION]

    internal static IO<Unit> Register(string label, rhino_watch watch, NativeEntry<rhino_event> receive)
        => unitIO.Bind(_ => Native.Available ? Registered(label, watch, receive) : IO.fail<Unit>(Native.Unavailable));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Registered(string label, rhino_watch watch, NativeEntry<rhino_event> receive)
        => Native.Register(label, receive, (session, context, handle) => {
            rhino_watch held = watch;
            return DocumentNative.rhino_watch_register(session, &held, new() { on = &Raised, released = &Native.Released, context = context }, handle);
        }).Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_event* raised) => Native.Dispatch<NativeEntry<rhino_event>>(context, receive => receive(raised));

    // --- [READS]

    internal static RaisedEvent Read(rhino_event* raised)
        => new(
            raised->kind, raised->document, raised->serial, raised->id,
            [.. new ReadOnlySpan<Guid>(raised->ids, checked((int)raised->id_count))],
            [.. new ReadOnlySpan<uint>(raised->numbers, checked((int)raised->number_count))],
            checked((int)raised->split), Native.Text(raised->text), raised->value, raised->previous, raised->index, raised->flag);
}
