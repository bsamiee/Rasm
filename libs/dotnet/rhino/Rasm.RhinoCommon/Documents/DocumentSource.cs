using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Microsoft.VisualStudio.Threading;
using ObjCRuntime;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record DocumentSource {
    public sealed record Live(RhinoDoc Document) : DocumentSource;

    public sealed record Active : DocumentSource {
        internal static Option<RhinoDoc> Open => Optional(RhinoDoc.ActiveDoc).Filter(static open => !open.IsClosing);
    }

    public sealed record Modeless : DocumentSource;
    public sealed record Target : DocumentSource;
    public sealed record Keyed(uint Serial) : DocumentSource;

    public sealed record Window(FilePath Path) : DocumentSource {
        public bool Close { get; init; }
        public bool Interactive { get; init; }
    }

    public sealed record NewWindow(Option<FilePath> Template = default) : DocumentSource;
    public sealed record Headless(Option<FilePath> Template = default) : DocumentSource;

    public sealed record Read(FilePath Path, ReadFormat Format = default) : DocumentSource {
        public bool AllowDamage { get; init; }
    }

    public sealed record Holding(Seq<GeometryPair> Members, Option<DocumentUnits> Units = default) : DocumentSource;

    private static readonly FileExtension s_worksession = FileExtension.Create(".rws");

    public static implicit operator DocumentSource(RhinoDoc document) => new Live(document);
    public static implicit operator DocumentSource(FilePath path) => new Read(path);

    // --- [SCOPES]

    public IO<T> Use<T>(Func<RhinoDoc, IO<T>> body)
        => (this switch {
            Live live => IO.pure(live.Document),
            Active => IO.lift(static () => Conversions.Required(Active.Open)),
            Modeless modeless => Current(modeless, static documents => documents.modeless),
            Target target => Current(target, static documents => documents.target),
            Keyed keyed => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(keyed.Serial), subject: keyed.Serial)),
            Window { Close: true } window when !OperatingSystem.IsMacOS() => IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, window)),
            Window window => Shown(window),
            NewWindow fresh => IO.lift(() => Conversions.Required(RhinoDoc.Create(Conversions.Unset(fresh.Template.Map(static template => template.To()))))),
            Headless headless => Owned(Created(headless.Template)),
            Read read => Owned(read.Format.OpenHeadless(read.Path, read.AllowDamage)),
            Holding holding =>
                from doc in Owned(Created(None))
                from units in holding.Units.Traverse(units => units.Write(doc)).As()
                from added in ObjectEdits.Add(doc, holding.Members)
                select doc,
        }).OnMainThread.Bind(doc => IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber) switch {
            null => Fin.Fail<RhinoDoc>(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)),
            { IsClosing: true } => Fault.Of(RhinoReason.Unfinished, doc.RuntimeSerialNumber),
            var found => found,
        }).OnMainThread.Bind(body)).Bracket();

    private static unsafe IO<RhinoDoc> Current(DocumentSource source, Func<rhino_documents, uint> serial)
        => IO.lift(() => OperatingSystem.IsMacOS()
            ? Native.Value<rhino_documents>(source, NativeMethods.rhino_documents_read)
                .Map(serial)
                .Bind(static held => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(held), subject: held))
            : Fault.Of(RhinoReason.Unsupported, source));

    private static IO<RhinoDoc> Owned(IO<RhinoDoc> open)
        => Scopes.Acquired(
                open.Map(static doc => (Document: doc, Serial: doc.RuntimeSerialNumber)),
                static held => IO.lift(() => {
                    if (RhinoDoc.FromRuntimeSerialNumber(held.Serial) is { } live) live.Dispose();
                }).OnMainThread)
            .Map(static held => held.Document);

    private static IO<RhinoDoc> Created(Option<FilePath> template)
        => from readable in template.Traverse(static path => IO.lift(Fault.Unless(ModelFormat.Accepts(path), RhinoReason.Unreadable, path)) >> path.Readable(allowDamage: true)).As()
           let create = IO.lift(() => Conversions.Required(RhinoDoc.CreateHeadless(Conversions.Unset(readable.Map(static path => path.To())))))
           from doc in (readable.IsSome ? ReadHeadless(create) : create).OnMainThread
           select doc;

    internal static IO<RhinoDoc> ReadHeadless(IO<RhinoDoc> open)
        => IO.lift(static () => new ConcurrentBag<RhinoDoc>()).Bind(held =>
            (DocumentEvents.Opening.WithHeadless().Choose(static args => Optional(args.Document)).Subscribe(held.Add) >> open)
                .Ensuring(IO.lift(() => GC.KeepAlive(held)))).Bracket();

    // --- [WINDOWS]

    [SupportedOSPlatform("macos")]
    public static Option<uint> SerialOf(NSDocument document) {
        NativeHandle type = Class.GetHandle("MRDocument");
        Selector selector = new("runtimeSerialNumber");
        try {
            return type != NativeHandle.Zero && document.IsKindOfClass(new Class(type)) && document.RespondsToSelector(selector)
                ? Conversions.Present(ReadDocumentSerial(document.Handle, selector.Handle))
                : None;
        } finally {
            GC.KeepAlive(document);
        }
    }

    [SupportedOSPlatform("macos")]
    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial uint ReadDocumentSerial(nint document, nint selector);

    [SupportedOSPlatform("macos")]
    public static Option<NSDocument> AppKitDocument(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return Optional(NSDocumentController.SharedDocumentController.Documents.SingleOrDefault(window => SerialOf(window) == Some(serial)));
    }

    internal static IO<Unit> SetModified(RhinoDoc doc, bool modified)
        => when(IO.lift(() => doc.Modified != modified && (!OperatingSystem.IsMacOS() || !doc.IsHeadless)),
            modified && OperatingSystem.IsMacOS() ? Changed(doc) : IO.lift(() => ignore(doc.Modified = modified))).As().OnMainThread;

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Changed(RhinoDoc current)
        => IO.lift(() => Conversions.Required(AppKitDocument(current), subject: current.RuntimeSerialNumber).Bind(window => {
            window.UpdateChangeCount(NSDocumentChangeType.Done);
            return Fault.Unless(current.Modified, RhinoReason.Declined, current.RuntimeSerialNumber);
        }));

    private static IO<RhinoDoc> Shown(Window window) {
        bool session = FileTypeRow.Accepts([s_worksession], window.Path);
        return window.Path.Readable(allowDamage: true).Bind(_ => (
               from caller in IO.env
               from turns in IO.lift(static () => new AsyncAutoResetEvent())
               from viewsReady in atomIO(HashSet<uint>())
               from watch in Scopes.Owned(
                   DocumentEvents.ViewsReady.Within(args => viewsReady.SwapIO(held => held.Add(args.DocumentSerialNumber)).Map(unit) >> IO.lift(turns.Set))
                   >> (HostEvent.Of<ViewEventArgs>(static h => RhinoView.Create += h, static h => RhinoView.Create -= h).Signal()
                       + DocumentEvents.Closing.Signal()).Within(_ => IO.lift(turns.Set)))
               from opened in Claim(window, session
                   ? IO.lift(() => Conversions.Required(Worksession.Open(window.Path), subject: window.Path)).Map(static doc => (doc, false))
                   : OpenWindow(window, caller)).Uninterrupted
               from shown in IO.lift(() => RhinoDoc.Live(opened.Serial).ToFin(Fault.Of(RhinoReason.Unfinished, opened.Serial))
                       .Map(doc => session || opened.Reused || doc.IsHeadless || doc.Views.Any() || viewsReady.Value.Contains(opened.Serial))).OnMainThread
                   .Bind(ready => unless(ready, Session.Waited(token => turns.WaitAsync(token).ToUnit())).As().Map(_ => ready))
                   .RepeatUntil(static ready => ready)
               from released in watch.Release
               select opened.Document).OnMainThread);
    }

    private static IO<(RhinoDoc Document, uint Serial, bool Reused)> Claim(Window window, IO<(RhinoDoc Document, bool Reused)> open)
        => from existing in IO.lift(() => window.Close
               ? toHashSet(RhinoDoc.OpenDocuments(includeHeadless: true).Select(static doc => doc.RuntimeSerialNumber))
               : HashSet<uint>())
           from result in open
           let serial = result.Document.RuntimeSerialNumber
           let reused = result.Reused || existing.Contains(serial)
           from claimed in (window.Close, reused) switch {
               (false, _) => unitIO,
               (true, true) => IO.fail<Unit>(Fault.Of(RhinoReason.Taken, window.Path)),
               (true, false) when OperatingSystem.IsMacOS() => Scopes.Released(CloseWindow(serial).OnMainThread),
               (true, false) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, window)),
           }
           select (result.Document, serial, reused);

    private static IO<(RhinoDoc Document, bool Reused)> OpenWindow(Window window, EnvIO caller)
        => IO.lift(() => {
            RhinoDoc? doc = window.Interactive
                ? RhinoDoc.OpenInteractive(window.Path, out bool reused)
                : RhinoDoc.Open(window.Path, out reused);
            return (Document: doc, Reused: reused);
        }).Bind(result => result.Document switch {
            { } doc => IO.pure((doc, result.Reused)),
            null when OperatingSystem.IsMacOS() => OpenMac(window.Path, caller),
            null => IO.fail<(RhinoDoc, bool)>(Fault.Of(RhinoReason.Unreadable, window.Path)),
        });

    [SupportedOSPlatform("macos")]
    private static IO<(RhinoDoc Document, bool Reused)> OpenMac(FilePath path, EnvIO caller)
        => (from url in use(() => NSUrl.FromFilename(path.To()))
            from completion in IO.lift(static () => new TaskCompletionSource<Fin<(NSDocument Window, bool Reused)>>(TaskCreationOptions.RunContinuationsAsynchronously))
            from ending in ApplicationEvents.Closing.Subscribe(_ => ignore(completion.TrySetResult(Fault.Of(RhinoReason.Unfinished, path))))
            from running in IO.lift(() => Fault.Unless(!RhinoApp.IsClosing, RhinoReason.Unfinished, path))
            from requested in IO.lift(() => NSDocumentController.SharedDocumentController.OpenDocument(url, display: true, (window, reused, error) =>
                ignore(completion.TrySetResult(Optional(window).ToFin(Fault.Of(RhinoReason.Unreadable, (path, error?.LocalizedDescription))).Map(held => (held, reused)))
                    ? unit
                    : CloseAbandoned(window, reused))))
            from outcome in Session.Waited(completion.Task.WaitAsync).Scoped(Some(caller))
                | @catch(error => IO.lift(() => completion.TrySetCanceled(caller.Token))
                    .Bind(cancelled => cancelled
                        ? unitIO
                        : IO.liftAsync(environment => completion.Task.WaitAsync(environment.Token))
                            .Map(static late => late.Map(static held => Abandoned(held.Window, held.Reused)).IfFail(unit)))
                    .OnMainThread.Uninterrupted >> IO.fail<Fin<(NSDocument Window, bool Reused)>>(error))
            from opened in IO.lift(outcome)
            from document in IO.lift(() => SerialOf(opened.Window).Match(
                Some: static serial => RhinoDoc.Live(serial).ToFin(Fault.Of(RhinoReason.Missing, serial)),
                None: () => Conversions.Required(RhinoDoc.FromFilePath(opened.Window.FileUrl?.Path ?? path.To()), subject: path)))
                .OnMainThread
                | @catch(error => IO.lift(() => Abandoned(opened.Window, opened.Reused)).OnMainThread.Uninterrupted >> IO.fail<RhinoDoc>(error))
            select (document, opened.Reused)).Bracket();

    [SupportedOSPlatform("macos")]
    private static Unit CloseAbandoned(NSDocument? window, bool reused)
        => RhinoApp.IsOnMainThread
            ? Abandoned(window, reused)
            : ignore(Session.StartAsync(IO.lift(() => Abandoned(window, reused)).OnMainThread.Uninterrupted));

    [SupportedOSPlatform("macos")]
    private static Unit Abandoned(NSDocument? window, bool reused) => reused ? unit : Optional(window).Iter(static held => held.Close());

    [SupportedOSPlatform("macos")]
    private static IO<Unit> CloseWindow(uint serial)
        => IO.lift(() => NativeMethods.rhino_document_close(serial).ToFin(serial, unit))
            | @catch(static error => error.Only(RhinoReason.Missing), static _ => unitIO);
}
