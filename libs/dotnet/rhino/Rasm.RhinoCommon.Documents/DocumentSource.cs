using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowClose { Keep, Close }

// --- [MODELS] --------------------------------------------------------------------------

public closed record DocumentSource {
    public sealed record Live(RhinoDoc Document) : DocumentSource;

    public sealed record Active : DocumentSource;

    public sealed record Modeless : DocumentSource;

    public sealed record Target : DocumentSource;

    public sealed record Keyed(uint Serial) : DocumentSource;

    public sealed record Window(FilePath Path, WindowClose Close = WindowClose.Keep) : DocumentSource {
        public bool Interactive { get; init; }
    }

    public sealed record NewWindow(Option<FilePath> Template = default) : DocumentSource;

    public sealed record Headless(Option<FilePath> Template = default) : DocumentSource;

    public sealed record Read(FilePath Path, ReadFormat Format = default) : DocumentSource;

    public sealed record Holding(Seq<GeometryPair> Members, Option<DocumentUnits> Units = default) : DocumentSource;

    private static readonly FileExtension s_worksession = FileExtension.Create(".rws");

    public static implicit operator DocumentSource(RhinoDoc document) => new Live(document);

    // --- [SCOPES]

    public IO<T> Use<T>(Func<RhinoDoc, IO<T>> body)
        => (this switch {
            Live live => IO.pure(live.Document),
            Active => IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc)),
            Modeless => Current(static documents => documents.modeless),
            Target => Current(static documents => documents.target),
            Keyed keyed => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(keyed.Serial), subject: keyed.Serial)),
            Window { Close: WindowClose.Close } window when !OperatingSystem.IsMacOS() => IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, window)),
            Window window => Shown(window),
            NewWindow fresh => IO.lift(() => Conversions.Required(RhinoDoc.Create(Conversions.Unset(fresh.Template.Map(static template => template.To()))))),
            Headless headless => Owned(Created(headless.Template)),
            Read read => Owned(read.Format.OpenHeadless(read.Path)),
            Holding holding =>
                from doc in Owned(Created(None))
                from units in holding.Units.Traverse(units => units.Write(doc)).As()
                from added in ObjectEdits.Add(doc, holding.Members)
                select doc,
        }).OnMainThread.Bind(body).Bracket();

    private static unsafe IO<RhinoDoc> Current(Func<rhino_documents, uint> serial)
        => IO.lift(() => OperatingSystem.IsMacOS()
            ? Native.Value<rhino_documents>(typeof(DocumentSource), static documents => DocumentNative.rhino_documents_read(documents))
                .Map(serial)
                .Bind(static held => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(held), subject: held))
            : Conversions.Required(RhinoDoc.ActiveDoc));

    private static IO<RhinoDoc> Owned(IO<RhinoDoc> open) => use(open, static held => IO.lift(held.Dispose).OnMainThread).Uninterrupted;

    private static IO<RhinoDoc> Created(Option<FilePath> template)
        => IO.lift(() => Conversions.Required(RhinoDoc.CreateHeadless(Conversions.Unset(template.Map(static path => path.To())))))
            .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unreadable, template, inner: error) : error);

    // --- [WINDOWS]

    private static IO<RhinoDoc> Shown(Window window) {
        bool session = window.Path.Extension.Exists(static held => string.Equals(held.To(), s_worksession.To(), StringComparison.OrdinalIgnoreCase));
        return from signal in IO.lift(static () => memoUnsafe(static (uint serial) => new TaskCompletionSource<Fin<Unit>>(TaskCreationOptions.RunContinuationsAsynchronously)))
               from watch in Products.Owned(
                   DocumentEvents.ViewsReady.Subscribe(args => signal(args.DocumentSerialNumber).TrySetResult(Fin.Succ(unit)))
                   >> DocumentEvents.Closing.Subscribe(args => signal(args.DocumentSerialNumber).TrySetResult(Fault.Of(RhinoReason.Unfinished, args.DocumentSerialNumber))))
               from opened in Claim(window, session
                   ? IO.lift(() => Conversions.Required(Worksession.Open(window.Path), subject: window.Path)).Map(static doc => (doc, false))
                   : Open(window)).Uninterrupted
               from waiting in IO.lift(() => !session && !opened.Reused && !opened.Document.IsHeadless &&
                   (opened.Document.IsOpening || opened.Document.IsInitializing || opened.Document.Views.ActiveView is null)).OnMainThread
               from ready in when(waiting,
                   Session.Waited(token => signal(opened.Serial).Task.WaitAsync(token)).Bind(static outcome => IO.lift(outcome))).As()
               from available in IO.lift(() => Fault.Unless(RhinoDoc.FromRuntimeSerialNumber(opened.Serial) is { IsClosing: false },
                   RhinoReason.Unfinished, opened.Serial)).OnMainThread
               from released in watch.Release
               select opened.Document;
    }

    private static IO<(RhinoDoc Document, uint Serial, bool Reused)> Claim(Window window, IO<(RhinoDoc Document, bool Reused)> open)
        => from existing in IO.lift(() => window.Close == WindowClose.Close
               ? toHashSet(RhinoDoc.OpenDocuments(includeHeadless: true).Select(static doc => doc.RuntimeSerialNumber))
               : HashSet<uint>())
           from result in open
           let serial = result.Document.RuntimeSerialNumber
           let reused = result.Reused || existing.Contains(serial)
           from claimed in window.Close switch {
               WindowClose.Keep => unitIO,
               WindowClose.Close when reused => IO.fail<Unit>(Fault.Of(RhinoReason.Taken, window.Path)),
               WindowClose.Close when OperatingSystem.IsMacOS() => Products.Released(CloseWindow(serial).OnMainThread),
               _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, window.Close)),
           }
           select (result.Document, serial, reused);

    private static IO<(RhinoDoc Document, bool Reused)> Open(Window window)
        => IO.lift(() => {
            RhinoDoc? doc = window.Interactive
                ? RhinoDoc.OpenInteractive(window.Path, out bool reused)
                : RhinoDoc.Open(window.Path, out reused);
            return (Document: doc, Reused: reused);
        }).Bind(result => result.Document switch {
            { } doc => IO.pure((doc, result.Reused)),
            null when OperatingSystem.IsMacOS() => OpenMac(window.Path),
            null => IO.fail<(RhinoDoc, bool)>(Fault.Of(RhinoReason.Unreadable, window.Path)),
        });

    [SupportedOSPlatform("macos")]
    private static IO<(RhinoDoc Document, bool Reused)> OpenMac(FilePath path)
        => (from url in use(() => NSUrl.FromFilename(path.To()))
            from opened in Session.Waited(_ => {
                TaskCompletionSource<(NSDocument? Window, bool Reused, NSError? Error)> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
                NSDocumentController.SharedDocumentController.OpenDocument(url, display: true,
                    (window, reused, error) => completion.TrySetResult((window, reused, error)));
                return completion.Task;
            })
            from window in IO.lift(Optional(opened.Window).ToFin(Fault.Of(RhinoReason.Unreadable, (path, opened.Error?.LocalizedDescription))))
            from document in IO.lift(() => SerialNumber(window).Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
                    .ToFin(Fault.Of(RhinoReason.Missing, path)))
                .OnMainThread
                | @catch(error => unless(opened.Reused, IO.lift(window.Close).OnMainThread).As() >> IO.fail<RhinoDoc>(error))
            select (document, opened.Reused)).Bracket();

    [SupportedOSPlatform("macos")]
    private static Option<uint> SerialNumber(NSDocument window) {
        using NSString key = new("runtimeSerialNumber");
        return window.ValueForKey(key) is NSNumber serial ? Conversions.Present(serial.UInt32Value) : None;
    }

    [SupportedOSPlatform("macos")]
    private static IO<Unit> CloseWindow(uint serial)
        => IO.lift(() => toSeq(NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>())
            .Find(window => SerialNumber(window) == Some(serial)))
            .Bind(window => window.Match(
                Some: static held => IO.lift(held.Close),
                None: () => IO.lift(() => Fault.Unless(RhinoDoc.FromRuntimeSerialNumber(serial) is null, RhinoReason.Missing, serial))));
}
