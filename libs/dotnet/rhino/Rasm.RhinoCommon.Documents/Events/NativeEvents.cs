using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ObjectRevision(Guid Id, uint RuntimeSerialNumber) {
    public IO<Option<RhinoObject>> Resolve => IO.lift(Find).OnMainThread;

    public Option<RhinoObject> Find() => Conversions.Present(RuntimeSerialNumber).Bind(static serial => Optional(RhinoObject.FromRuntimeSerialNumber(serial)));

    public static ObjectRevision Of(RhinoObject owner) => new(owner.Id, owner.RuntimeSerialNumber);
}

public enum RenderMeshChange {
    SingleObject = (int)rhino_render_mesh_change.single_object,
    WholeDocument = (int)rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (int)rhino_render_mesh_change.document_render_meshes,
}

public closed record RaisedEvent(uint DocumentSerial) {
    public sealed record Bare(uint DocumentSerial) : RaisedEvent(DocumentSerial);

    public sealed record OfObject(
        uint DocumentSerial, ObjectRevision Revision, ObjectRevision Previous, uint MeshType, RenderMeshChange RenderMeshes, uint Decal, uint PreviousDecal)
        : RaisedEvent(DocumentSerial);

    public sealed record OfSelection(uint DocumentSerial, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, int Cleared) : RaisedEvent(DocumentSerial);

    public sealed record OfAlias(uint DocumentSerial, AliasChange Change, int Index, Option<CommandAlias> Previous) : RaisedEvent(DocumentSerial);

    public sealed record OfDocument(uint DocumentSerial, uint PreviousSerial, rhino_rendering_info Setting, bool Merge) : RaisedEvent(DocumentSerial) {
        public Option<RhinoDoc> Previous => Opened(PreviousSerial);
    }

    public sealed record OfContent(
        uint DocumentSerial, Guid Content, Guid ContentType, Guid Group, Guid PreviousGroup, string Before, string After, rhino_content_text Text, rhino_content_kind Kind, bool Entering)
        : RaisedEvent(DocumentSerial);

    public sealed record OfContents(uint DocumentSerial, Guid Editor, Seq<Guid> Contents, Seq<Guid> Editable, Seq<Guid> ExcludedEngines, bool NameLoaded) : RaisedEvent(DocumentSerial);

    public sealed record OfRendering(uint DocumentSerial, Guid Session, Guid Copy, bool Succeeded, bool Busy) : RaisedEvent(DocumentSerial);

    public sealed record OfToolbar(uint DocumentSerial, Guid File, Guid Macro) : RaisedEvent(DocumentSerial);

    public sealed record OfId(uint DocumentSerial, Guid Id) : RaisedEvent(DocumentSerial);

    public Option<RhinoDoc> Document => Opened(DocumentSerial);

    private static Option<RhinoDoc> Opened(uint serial) => Conversions.Present(serial).Bind(static id => Optional(RhinoDoc.FromRuntimeSerialNumber(id)));

    internal static unsafe RaisedEvent Read(rhino_event* raised) {
        uint document = raised->document;
        rhino_event_data* data = &raised->data;
        return raised->data_kind switch {
            rhino_event_data_kind.none or rhino_event_data_kind.layer_deletion => new Bare(document),
            rhino_event_data_kind.@object => new OfObject(
                document, Revision(data->@object.@object), Revision(data->@object.previous),
                data->@object.mesh_type, (RenderMeshChange)data->@object.render_meshes, data->@object.decal, data->@object.previous_decal),
            rhino_event_data_kind.selection => new OfSelection(
                document, Rows(data->selection.selected, data->selection.selected_count).Map(Revision).Strict(),
                Rows(data->selection.deselected, data->selection.deselected_count).Map(Revision).Strict(), data->selection.cleared),
            rhino_event_data_kind.alias => new OfAlias(
                document, (AliasChange)data->alias.change, data->alias.index, data->alias.previous_alias.count is 0 ? None
                    : Some(new CommandAlias(Native.Text(data->alias.previous_alias), Native.Text(data->alias.previous_macro), data->alias.previous_instant))),
            rhino_event_data_kind.document => new OfDocument(document, data->document.previous, data->document.setting, data->document.merge),
            rhino_event_data_kind.content => new OfContent(
                document, data->content.content, data->content.content_type, data->content.group, data->content.previous_group,
                Native.Text(data->content.before), Native.Text(data->content.after), data->content.text, data->content.kind, data->content.entering),
            rhino_event_data_kind.contents => new OfContents(
                document, data->contents.editor, Rows(data->contents.contents, data->contents.content_count),
                Rows(data->contents.editable, data->contents.editable_count),
                Rows(data->contents.excluded_engines, data->contents.excluded_engine_count), data->contents.name_loaded),
            rhino_event_data_kind.render => new OfRendering(document, data->render.session, data->render.clone, data->render.succeeded, data->render.busy),
            rhino_event_data_kind.toolbar => new OfToolbar(document, data->toolbar.file, data->toolbar.macro),
            rhino_event_data_kind.id => new OfId(document, data->id),
        };

        static ObjectRevision Revision(rhino_object_revision held) => new(held.id, held.serial);

        static Seq<T> Rows<T>(T* rows, nuint count) where T : unmanaged => [.. new ReadOnlySpan<T>(rows, checked((int)count))];
    }
}

public closed record EventRow<TEvent>(Type Case) where TEvent : class {
    public sealed record Watched(Type Case, rhino_event_flags Kind, Func<RaisedEvent, Option<TEvent>> Read) : EventRow<TEvent>(Case) {
        public Option<HostEvent<TEvent>> Fallback { get; init; }
    }

    public sealed record Hosted(Type Case, HostEvent<TEvent> Source) : EventRow<TEvent>(Case);
}

public sealed record EventFamily<TEvent>(string Label, Func<TEvent, Option<uint>> Document, params Seq<EventRow<TEvent>> Rows) where TEvent : class {
    public Option<Guid> Subject { get; init; }

    public bool Inline { get; init; } = true;

    public unsafe WatchedEvent<TCase> Of<TCase>() where TCase : class, TEvent {
        Type wanted = typeof(TCase);
        Seq<EventRow<TEvent>> selected = Rows.Filter(row => wanted.IsAssignableFrom(row.Case) || row.Case.IsAssignableFrom(wanted)).Strict();
        Seq<EventRow<TEvent>.Hosted> hosted = toSeq(selected.OfType<EventRow<TEvent>.Hosted>()).Strict();
        Seq<EventRow<TEvent>.Watched> watched = toSeq(selected.OfType<EventRow<TEvent>.Watched>()).Strict();
        bool covered = watched.ForAll(row => row.Fallback.IsSome || hosted.Exists(source => source.Case == row.Case));
        ILookup<rhino_event_flags, Func<RaisedEvent, Option<TEvent>>> readers = watched.ToLookup(static row => row.Kind, static row => row.Read);
        rhino_event_flags kinds = watched.Fold(default(rhino_event_flags), static (mask, row) => mask | row.Kind);
        HostEvent<TEvent> independent = Monoid.combine(hosted.Map(static row => row.Source));
        HostEvent<TEvent> managed = independent + Monoid.combine(watched.Choose(static row => row.Fallback));

        IO<Unit> Subscribe(HostEvent<TEvent> source, HeadlessSources headless, Option<uint> document, Action<TCase> deliver)
            => source.Choose(raised => Optional(raised as TCase).Filter(held =>
                (headless.HasFlag(HeadlessSources.Application) || !RhinoApp.IsRunningHeadless)
                && document.Match(
                    Some: wanted => Document(held) == Some(wanted),
                    None: () => headless.HasFlag(HeadlessSources.Documents)
                        || !Document(held).Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Exists(static doc => doc.IsHeadless))))
                .Subscribe(deliver);

        return new(Label, (headless, document, deliver) => IO.lift(static () => Native.Available).Bind(available => available switch {
            false when !covered => IO.fail<Unit>(Native.Unavailable),
            false => Subscribe(managed, headless, document, deliver),
            true when watched.IsEmpty => Subscribe(independent, headless, document, deliver),
            true => Scopes.Attached(EventWatches.Register(
                Label, new rhino_watch {
                    kinds = kinds, subject = Conversions.Unset(Subject), document = Conversions.Unset(document), headless = (rhino_headless_flags)headless,
                    delivery = Inline ? rhino_event_delivery.main_thread : rhino_event_delivery.posted,
                },
                raised => {
                    RaisedEvent copy = RaisedEvent.Read(raised);
                    return toSeq(readers[raised->kind]).Choose(read => read(copy).Bind(static found => Optional(found as TCase)))
                        .Iter(deliver).Return(rhino_status.done);
                }) >> Subscribe(independent, headless, document, deliver)),
        }), Document);
    }
}

public sealed record NamedCallback(string Name) {
    private const string HandledEntry = "handled";

    public IO<Unit> Register(Func<NamedParametersEventArgs, IO<Unit>> react)
        => Scopes.Acquired(IO.lift(() =>
                from valid in Fault.Unless(!string.IsNullOrEmpty(Name) && !Name.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, Name)
                from free in Fault.Unless(Registered(owner: null)?.ContainsKey(Name) is not true, RhinoReason.Taken, Name)
                let handler = new EventHandler<NamedParametersEventArgs>((_, args) => ignore(Session.Run(
                    (IO.lift(() => react(args)).Flatten() >> IO.lift(() => args.Set(HandledEntry, value: true))).OnMainThread, Name)))
                from registered in Try.lift(() => HostUtils.RegisterNamedCallback(Name, handler)).Run().MapFail(error => Remove(handler).Return(error))
                select handler).OnMainThread,
            handler => IO.lift(() => Remove(handler)).OnMainThread).Map(unit);

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    private static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>>? Registered([UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    private Unit Remove(EventHandler<NamedParametersEventArgs> handler)
        => ReferenceEquals(Registered(owner: null)?.GetValueOrDefault(Name), handler) ? fun(() => HostUtils.RemoveNamedCallback(Name))() : unit;

    public static Option<Unit> Handled(NamedParametersEventArgs args) => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);

    public IO<T> Call<T>(Action<NamedParametersEventArgs> arguments, Func<NamedParametersEventArgs, Option<T>> read)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => arguments(args))
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(Name, args), RhinoReason.Declined, Name))
            from value in IO.lift(Conversions.Required(read(args), subject: Name))
            select value).Bracket().OnMainThread;
}

public sealed unsafe record LayerDeletion(RhinoDoc Document, Seq<Layer> Layers, bool Quiet) {
    public static HostQuestion<LayerDeletion, Seq<Layer>> Asked { get; } = new(nameof(LayerDeletion), static (headless, document, answer) =>
        EventWatches.Register(
            nameof(LayerDeletion),
            new rhino_watch {
                kinds = rhino_event_flags.delete_layer_check, document = Conversions.Unset(document), headless = (rhino_headless_flags)headless,
                delivery = rhino_event_delivery.any_thread,
            },
            raised => Answered(raised, answer)));

    private static rhino_status Answered(rhino_event* raised, Func<LayerDeletion, Seq<Layer>> answer) {
        rhino_layer_deletion_event asking = raised->data.layer_deletion;
        Span<int> layers = new(asking.layers, checked((int)asking.count));
        Seq<int> asked = [.. layers];
        Optional(RhinoDoc.FromRuntimeSerialNumber(raised->document))
            .Map(document => {
                Seq<Option<Layer>> rows = asked.Map(index => Optional(document.Layers.FindIndex(index))).Strict();
                LanguageExt.HashSet<Guid> kept = toHashSet(answer(new LayerDeletion(document, rows.Choose(identity).Strict(), asking.quiet)).Map(static layer => layer.Id));
                return rows.Map(row => row.Filter(layer => kept.Contains(layer.Id)).Map(static layer => layer.Index).IfNone(-1)).Strict();
            })
            .IfNone(() => asked.Map(static _ => -1).Strict())
            .AsSpan()
            .CopyTo(layers);
        return rhino_status.done;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EventRow {
    public static EventRow<TEvent>.Watched Of<TEvent, TCase>(rhino_event_flags kind, Func<RaisedEvent, Option<TCase>> read) where TEvent : class where TCase : class, TEvent
        => Of<TEvent, RaisedEvent, TCase>(kind, read);

    public static EventRow<TEvent>.Watched Of<TEvent, TRaised, TCase>(rhino_event_flags kind, Func<TRaised, Option<TCase>> read)
        where TEvent : class where TRaised : RaisedEvent where TCase : class, TEvent
        => new(typeof(TCase), kind, raised => read((TRaised)raised).Map<TEvent>(static found => found));

    public static EventRow<TEvent> Of<TEvent, TCase>(HostEvent<TCase> source) where TEvent : class where TCase : class, TEvent
        => new EventRow<TEvent>.Hosted(typeof(TCase), source.Choose(static found => Some<TEvent>(found)));
}

internal static unsafe class EventWatches {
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
}
