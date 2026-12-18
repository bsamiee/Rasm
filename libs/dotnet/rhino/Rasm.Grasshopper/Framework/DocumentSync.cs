using System.ComponentModel;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Data.Files;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Persistence;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Framework;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditorVisibility {
    Closed,
    Hidden,
    Visible,
    ShuttingDown,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentLink(Option<RhinoDoc> Rhino, Option<Document> Grasshopper, EditorVisibility Visibility);

public sealed record SynchronizedFrame<T>(ArchiveFrame<T> RhinoFrame, DocumentValueKey<T> GrasshopperKey)
    where T : notnull, IEquatable<T> {
    public IO<Unit> PushToGrasshopper(RhinoDoc rhino, Document grasshopper)
        => from value in ReadRhino(rhino)
           from current in DocumentValues.Read(grasshopper, GrasshopperKey)
           from written in when(!current.Exists(held => held.Equals(value)), DocumentValues.Write(grasshopper, GrasshopperKey, value)).As()
           select unit;

    public IO<Unit> PullFromGrasshopper(RhinoDoc rhino, Document grasshopper)
        => from writable in RhinoFrame.Writable(rhino)
           from stored in DocumentValues.Read(grasshopper, GrasshopperKey)
           from restored in stored.Traverse(value =>
               ReadRhino(rhino).Bind(held => when(!held.Equals(value), RhinoFrame.Restore(rhino, value)).As())).As()
           select unit;

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper)
        => Follow(
            rhino,
            grasshopper,
            DocumentEvents.Opened.WithHeadless().In(rhino).Signal()
                + DocumentEvents.PropertiesChanged.In(rhino).Signal()
                + DocumentEvents.UndoRedone.In(rhino).Signal());

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper, HostEvent<Unit> rhinoChanged)
        => Scopes.Owned(
            from syncing in atomIO((Active: false, Entered: false))
            from alive in atomIO(value: true)
            from rhinoClosed in DocumentEvents.Closing.WithHeadless().In(rhino).Subscribe(_ => ignore(alive.Swap(static _ => false)))
            from grasshopperClosed in HostEvent.Of<DocumentStateEventArgs>(
                    handler => grasshopper.StateChanged += handler,
                    handler => grasshopper.StateChanged -= handler)
                .Subscribe(args => ignore(args.NewState is DocumentState.Closing or DocumentState.Closed && alive.Swap(static _ => false)))
            from push in rhinoChanged.Within(_ => Guarded(syncing, alive, grasshopper, PushToGrasshopper(rhino, grasshopper)))
            from pull in DocumentValues.Changed(grasshopper, GrasshopperKey)
                .Within(_ => Guarded(syncing, alive, grasshopper, PullFromGrasshopper(rhino, grasshopper)))
            select unit).Map(unit);

    private IO<T> ReadRhino(RhinoDoc rhino)
        => use(static () => new FileWriteOptions()).Bind(options => RhinoFrame.Held(rhino, options)).Bracket().OnMainThread;

    private static IO<Unit> Guarded(Atom<(bool Active, bool Entered)> syncing, Atom<bool> alive, Document grasshopper, IO<Unit> sync)
        => Scopes.Acquired(
                IO.lift(() => alive.Value
                    && grasshopper.State is not (DocumentState.Closing or DocumentState.Closed)
                    && syncing.Swap(static held => held.Active ? (true, false) : (true, true)).Entered),
                entered => when(entered, syncing.SwapIO(static _ => (false, false)).Map(unit)).As())
            .Bind(entered => when(entered, sync).As())
            .Bracket();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSync {

    // --- [STATE]

    public static IO<DocumentLink> Current
        => IO.lift(static () => ReadLink(shuttingDown: false, hidden: false, closed: false, closingSerial: None)).OnMainThread;

    public static IO<Option<DocumentBag>> Bag => IO.lift(static () => Optional(Editor.Instance?.Documents)).OnMainThread;

    // --- [STREAMS]

    public static HostEvent<DocumentLink> Links { get; } = new(nameof(Links), static deliver => Scopes.Owned(
        from state in atomIO((ShuttingDown: false, Hidden: false, Closed: false, ClosingSerial: Option<uint>.None))
        from last in atomIO((Key: Option<(Option<uint> Rhino, Option<Guid> Grasshopper, EditorVisibility Visibility)>.None, Fresh: false))
        from editorRef in atomIO((Held: Option<Editor>.None, Changed: false))
        from documentRef in atomIO((Held: Option<Guid>.None, Changed: false))
        from editorSlot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
        from documentSlot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
        from cleanup in Scopes.Released(Scopes.Clear(documentSlot) >> Scopes.Clear(editorSlot))
        let emit = IO.lift(() => {
            (bool shuttingDown, bool hidden, bool closed, Option<uint> closingSerial) = state.Value;
            DocumentLink link = ReadLink(shuttingDown, hidden, closed, closingSerial);
            (Option<uint> Rhino, Option<Guid> Grasshopper, EditorVisibility Visibility) key = (
                link.Rhino.Map(static doc => doc.RuntimeSerialNumber),
                link.Grasshopper.Map(static doc => doc.Identity),
                link.Visibility);
            if (last.Swap(held => held.Key == Some(key) ? (held.Key, false) : (Some(key), true)).Fresh)
                deliver(link);
        }).OnMainThread
        let attachDocument = IO.lift(static () => Editor.Instance is { Documents: { Count: > 0 } bag } ? Optional(bag.Current) : Option<Document>.None)
            .Bind(active => active.Match(
                Some: doc => documentRef.Swap(held => held.Held == Some(doc.Identity) ? (held.Held, false) : (Some(doc.Identity), true)).Changed
                    ? Scopes.Replace(
                        documentSlot,
                        HostEvent.Of<DocumentStateEventArgs>(handler => doc.StateChanged += handler, handler => doc.StateChanged -= handler)
                            .Within(args => IO.lift(() => ignore(state.Swap(held => held with {
                                Hidden = args.NewState is DocumentState.Inactive && Editor.Instance is { Visible: false },
                            }))).OnMainThread >> emit))
                    : unitIO,
                None: () => documentRef.Swap(static held => held.Held.IsSome ? (Option<Guid>.None, true) : (Option<Guid>.None, false)).Changed
                    ? Scopes.Clear(documentSlot)
                    : unitIO)).OnMainThread
        let attachEditor = IO.lift(static () => Optional(Editor.Instance))
            .Bind(current => current.Match(
                Some: editor => editorRef.Swap(held => held.Held.Exists(existing => ReferenceEquals(existing, editor)) ? (held.Held, false) : (Some(editor), true)).Changed
                    ? Scopes.Replace(
                        editorSlot,
                        from shown in HostEvent.Of<EventArgs>(handler => editor.Shown += handler, handler => editor.Shown -= handler)
                            .Within(_ => IO.lift(() => ignore(state.Swap(static held => held with { Hidden = false, Closed = false }))) >> attachDocument >> emit)
                        from closing in HostEvent.Of<CancelEventArgs>(handler => editor.Closing += handler, handler => editor.Closing -= handler)
                            .Within(args => IO.lift(() => ignore(state.Swap(held => held with {
                                Hidden = args.Cancel || !editor.Visible,
                                Closed = !args.Cancel && !held.ShuttingDown,
                            }))).OnMainThread >> emit)
                        from closed in HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler)
                            .Within(_ => IO.lift(() => {
                                ignore(state.Swap(static held => held with { Hidden = false, Closed = true }));
                                ignore(documentRef.Swap(static _ => (Option<Guid>.None, false)));
                                ignore(editorRef.Swap(static _ => (Option<Editor>.None, false)));
                            }) >> Scopes.Clear(documentSlot) >> emit)
                        from resized in HostEvent.Of<EventArgs>(handler => editor.WindowStateChanged += handler, handler => editor.WindowStateChanged -= handler)
                            .Within(_ => IO.lift(() => ignore(state.Swap(held => held with { Hidden = !editor.Visible }))).OnMainThread >> emit)
                        from canvasDoc in HostEvent.Of<EventHandler, Unit>(
                                handler => editor.Canvas.DocumentChanged += handler,
                                handler => editor.Canvas.DocumentChanged -= handler,
                                static next => (_, _) => next(unit))
                            .Within(_ => attachDocument >> emit)
                        from bagChanged in DocumentBags.Changed(editor.Documents).Within(_ => attachDocument >> emit)
                        from bagModified in DocumentBags.DocumentModified(editor.Documents).Within(_ => emit)
                        select unit) >> attachDocument
                    : attachDocument,
                None: () => editorRef.Swap(static held => held.Held.IsSome ? (Option<Editor>.None, true) : (Option<Editor>.None, false)).Changed
                    ? Scopes.Clear(documentSlot) >> Scopes.Clear(editorSlot)
                    : unitIO)).OnMainThread
        from activated in DocumentEvents.Activated.Within(_ => IO.lift(() => ignore(state.Swap(static held => held with { ClosingSerial = None }))) >> attachEditor >> emit)
        from rhinoClosing in DocumentEvents.Closing.Within(args => IO.lift(() => ignore(state.Swap(held => held with { ClosingSerial = Some(args.DocumentSerialNumber) }))) >> emit)
        from appClosing in HostLifecycle.Closing.Within(_ => IO.lift(() => ignore(state.Swap(static held => held with { ShuttingDown = true }))) >> emit)
        from editorReady in Readiness.Changed.Within(stage => when(stage >= LoadState.Editor, attachEditor >> emit).As())
        from attached in attachEditor
        select unit).Map(unit));

    private static DocumentLink ReadLink(bool shuttingDown, bool hidden, bool closed, Option<uint> closingSerial) {
        Editor? editor = Editor.Instance;
        Option<RhinoDoc> rhino = (Optional(RhinoDoc.ActiveDoc) || Optional(editor?.CurrentDocument))
            .Filter(doc => !closingSerial.Exists(serial => serial == doc.RuntimeSerialNumber));
        Option<Document> grasshopper = editor is { Documents: { Count: > 0 } bag } ? Optional(bag.Current) : None;
        EditorVisibility visibility = shuttingDown
            ? EditorVisibility.ShuttingDown
            : editor is null || closed
                ? EditorVisibility.Closed
                : hidden || !editor.Visible
                    ? EditorVisibility.Hidden
                    : EditorVisibility.Visible;
        return new(rhino, grasshopper, visibility);
    }
}

public static class DocumentBags {

    // --- [EVENTS]

    public static HostEvent<DocumentBagEventArgs> Changed(DocumentBag bag)
        => HostEvent.Of<DocumentBagEventArgs>(handler => bag.Changed += handler, handler => bag.Changed -= handler);

    public static HostEvent<Unit> DocumentModified(DocumentBag bag)
        => new(nameof(DocumentBag.DocumentModified), deliver => Scopes.Acquired(IO.lift(() => {
            Atom<bool> live = Atom(value: true);
            void Handle(object? _, EventArgs __)
                => ignore(Try.lift(() => Conversions.Present(live.Value, unit).Iter(deliver))
                    .Run().IfFail(static error => Session.Failed(error, nameof(DocumentBag.DocumentModified))));
            bag.DocumentModified += Handle;
            Action release = () => bag.DocumentModified -= Handle;
            return (Live: live, Release: release);
        }), static held => IO.lift(() => {
            held.Live.Swap(static _ => false);
            held.Release();
        })).Map(unit));

    // --- [QUERIES]

    public static IO<Seq<DocumentStack>> InOpeningOrder(DocumentBag bag) => IO.lift(() => toSeq(bag.InOpeningOrder).Strict()).OnMainThread;

    public static IO<Seq<Document>> Unsaved(DocumentBag bag) => IO.lift(() => toSeq(bag.Unsaved).Strict()).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Document> TryOpenDocument(DocumentBag bag, FilePath path, OpenDocumentOptions options = OpenDocumentOptions.Default)
        => IO.lift(() => {
            string fullPath = path.To();
            HashSet<Guid> prior = toHashSet(toSeq(bag.All).Map(static stack => stack.Root.Identity));
            bool invoked = bag.TryOpenDocument(fullPath, options);
            Option<Document> opened = invoked
                ? (options.HasFlag(OpenDocumentOptions.Detach)
                    ? toSeq(bag.All).Find(stack => !prior.Contains(stack.Root.Identity))
                    : toSeq(bag.All).Find(stack => string.Equals(stack.Root.File.Path, fullPath, StringComparison.OrdinalIgnoreCase))
                        || toSeq(bag.All).Find(stack => !prior.Contains(stack.Root.Identity)))
                    .Map(static stack => stack.Head)
                : None;
            return opened.ToFin(Fault.Of(RhinoReason.Declined, path));
        }).OnMainThread;

    public static IO<Unit> RegisterAcceptHandler(DocumentBag bag, Document document, Action<Document> handler)
        => IO.lift(() => { bag.RegisterAcceptHandler(document, handler); }).OnMainThread;

    public static IO<Unit> RegisterRejectHandler(DocumentBag bag, Document document, Action<Document> handler)
        => IO.lift(() => { bag.RegisterRejectHandler(document, handler); }).OnMainThread;

    public static IO<Unit> FlushModifiedAutoSavesForShutdown(DocumentBag bag)
        => IO.lift(() => { bag.FlushModifiedAutoSavesForShutdown(); }).OnMainThread;
}
