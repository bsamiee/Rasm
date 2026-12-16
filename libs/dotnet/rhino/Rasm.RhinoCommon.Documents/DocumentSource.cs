using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Microsoft.VisualStudio.Threading;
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
            Window { Path.Extension: var extension } window when extension.Exists(static held => string.Equals(held.To(), s_worksession.To(), StringComparison.OrdinalIgnoreCase)) =>
                Closing(window, IO.lift(() => Conversions.Required(Worksession.Open(window.Path))).Map(static doc => (Document: doc, Reused: false))),
            Window window => Closing(window, Shown(window)),
            NewWindow fresh => IO.lift(() => Conversions.Required(RhinoDoc.Create(Conversions.Unset(fresh.Template.Map(static template => template.To()))))),
            Headless headless => Owned(Created(headless.Template)),
            Read read => Owned(read.Format.OpenHeadless(read.Path)),
            Holding holding =>
                from doc in Owned(Created(None))
                from units in holding.Units.Traverse(units => units.Write(doc)).As()
                from added in ObjectEdits.Add(doc, holding.Members)
                select doc,
        }).OnMainThread.Bind(body).Bracket();

    private static unsafe IO<RhinoDoc> Current(Func<rasm_rhino_documents, uint> serial)
        => IO.lift(() => OperatingSystem.IsMacOS()
            ? Native.Value<rasm_rhino_documents>(typeof(DocumentSource), static documents => DocumentNative.rasm_rhino_documents_read(documents))
                .Map(serial)
                .Bind(static held => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(held), subject: held))
            : Conversions.Required(RhinoDoc.ActiveDoc));

    private static IO<RhinoDoc> Owned(IO<RhinoDoc> open) => use(open, static held => IO.lift(held.Dispose).OnMainThread).Uninterrupted;

    private static IO<RhinoDoc> Created(Option<FilePath> template)
        => IO.lift(() => Conversions.Required(RhinoDoc.CreateHeadless(Conversions.Unset(template.Map(static path => path.To())))))
            .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unreadable, template, inner: error) : error);

    // --- [WINDOWS]

    private static IO<RhinoDoc> Closing(Window window, IO<(RhinoDoc Document, bool Reused)> opened)
        => window.Close switch {
            WindowClose.Keep => opened.Map(static held => held.Document),
            WindowClose.Close => OperatingSystem.IsMacOS() ? Closed(window, opened) : IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, window)),
        };

    private static IO<(RhinoDoc Document, bool Reused)> Shown(Window window)
        => from ready in IO.lift(static () => (Serials: Atom(HashSet<uint>()), Signal: new AsyncAutoResetEvent()))
           from watched in DocumentEvents.ViewsReady.Within(args => IO.lift(() => ready.Serials.Swap(held => held.TryAdd(args.DocumentSerialNumber))).Bind(_ => IO.lift(ready.Signal.Set)))
           from opened in window.Interactive
               ? Products.Of(() => (RhinoDoc.OpenInteractive(window.Path, out bool reused), reused))
               : Products.Of(() => (RhinoDoc.Open(window.Path, out bool reused), reused))
           from drawn in when(!opened.Out, Session.Waited(token => ready.Signal.WaitAsync(token).ToUnit())
               .RepeatUntil(_ => ready.Serials.Value.Contains(opened.Value.RuntimeSerialNumber))).As()
           select (opened.Value, opened.Out);

    [SupportedOSPlatform("macos")]
    private static IO<RhinoDoc> Closed(Window window, IO<(RhinoDoc Document, bool Reused)> opened)
        => opened.Bind(held => held.Reused
            ? IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Taken, window.Path))
            : use(IO.pure(held.Document), static doc => use(static () => new NSString("runtimeSerialNumber")).Bind(key => IO.lift(() =>
                    toSeq(NSDocumentController.SharedDocumentController.Documents)
                        .Find(document => document.ValueForKey(key) is NSNumber serial && serial.UInt32Value == doc.RuntimeSerialNumber)
                        .ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)))
                .Bind(shown => IO.lift(shown.Close)))
                .Bracket().OnMainThread));
}
