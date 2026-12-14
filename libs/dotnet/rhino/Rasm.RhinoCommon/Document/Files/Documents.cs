using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Document.Files;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record DocumentSource {
    public sealed record Live(RhinoDoc Doc) : DocumentSource;

    public sealed record Active() : DocumentSource;

    public sealed record Keyed(uint Serial) : DocumentSource;

    public sealed record Opened(InputPath Path) : DocumentSource;

    public sealed record WorkingCopy(InputPath Path) : DocumentSource;

    public sealed record Headless(Option<InputPath> Template) : DocumentSource;

    public sealed record Archive(InputPath Path, Option<ArchivableDictionary> Options) : DocumentSource;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Documents {

    // --- [SOURCES]

    public static IO<T> With<T>(DocumentSource source, Func<RhinoDoc, IO<T>> body)
        => source.Switch(
                 live: static live => IO.pure(live.Doc),
                 active: static _ => IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc)),
                 keyed: static keyed => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(keyed.Serial))),
                 opened: static opened => Opened(opened.Path),
                 workingCopy: static copy => OperatingSystem.IsMacOS()
                     ? WorkingCopy(copy.Path)
                     : IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, copy)),
                 headless: static headless => Owned(IO.lift(() => Conversions.Required(RhinoDoc.CreateHeadless(Conversions.Unset(headless.Template.Map(static template => (string)template)))))
                     .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unreadable, headless.Template, inner: error) : error)),
                 archive: static archive => Owned(IO.lift(() => Conversions.Required(RhinoDoc.OpenHeadless(archive.Path, archive.Options.ValueUnsafe())))))
            .OnUiThread().Bind(body).Bracket();

    private static IO<RhinoDoc> Owned(IO<RhinoDoc> open)
        => use(open, static held => IO.lift(held.Dispose).OnUiThread()).Uninterruptible();

    private static IO<RhinoDoc> Opened(InputPath path)
        => string.Equals(Path.GetExtension(path), ".rws", StringComparison.OrdinalIgnoreCase)
            ? IO.lift(() => Conversions.Required(Worksession.Open(path)))
            : OperatingSystem.IsMacOS()
                ? OpenedModel(path)
                : IO.lift(() => Conversions.Required(RhinoDoc.Open(path, out bool _)));

    [SupportedOSPlatform("macos")]
    private static IO<RhinoDoc> OpenedModel(string path)
        => OpenWindow(path).Bind(model => Ready(model.Document, path).OnUiThread());

    [SupportedOSPlatform("macos")]
    private static IO<(NSDocument Document, bool Reused)> OpenWindow(string path)
        => from url in use(() => NSUrl.FromFilename(path))
           let controller = NSDocumentController.SharedDocumentController
           from supported in IO.lift(() => {
               string type = controller.TypeForUrl(url, out NSError error);
               return error is null
                   ? Fault.Unless(controller.DocumentClassForType(type)?.Handle == controller.DocumentClassForType(controller.DefaultType).Handle,
                       RhinoReason.Unsupported, path)
                   : throw new NSErrorException(error);
           })
           from result in IO.liftAsync(environment => {
               TaskCompletionSource<(NSDocument Document, bool Reused)> opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
               controller.OpenDocument(url, display: true, (document, reused, error) =>
                   Session.Run(IO.lift(() => error is null
                       ? opened.TrySetResult((document, reused))
                       : opened.TrySetException(new NSErrorException(error)))));
               return opened.Task.WaitAsync(environment.Token);
           })
           select result;

    [SupportedOSPlatform("macos")]
    private static IO<RhinoDoc> WorkingCopy(string path)
        => use(
            OpenWindow(path).Bind(opened => opened.Reused
                ? IO.fail<NSDocument>(Fault.Of(RhinoReason.Taken, path))
                : IO.pure(opened.Document)),
            static held => IO.lift(held.Close).OnUiThread()).Uninterruptible().Bind(model => Ready(model, path).OnUiThread());

    [SupportedOSPlatform("macos")]
    private static IO<RhinoDoc> Ready(NSDocument model, string path)
        => (from changes in IO.lift(static () => new AsyncAutoResetEvent())
            let changed = IO.lift(changes.Set)
            from updated in Subscriptions.On<DocumentOpenEventArgs>(
                static handler => RhinoDoc.EndOpenDocumentInitialViewUpdate += handler,
                static handler => RhinoDoc.EndOpenDocumentInitialViewUpdate -= handler).Observe(_ => changes.Set())
            from removed in Subscriptions.On<DocumentEventArgs>(
                static handler => RhinoDoc.CloseDocument += handler,
                static handler => RhinoDoc.CloseDocument -= handler).Observe(_ => changes.Set())
            from shown in use(() => NSWindow.Notifications.ObserveDidBecomeMain((_, _) => Session.Run(changed)))
            from closed in use(() => NSWindow.Notifications.ObserveWillClose((_, _) => Session.Run(changed)))
            from initial in changed
            from found in IO.liftAsync(environment => changes.WaitAsync(environment.Token).ToUnit()).Bind(_ => IO.lift(() => Available(model, path)).OnUiThread()).RepeatUntil(static current => current.IsSome)
            from doc in IO.lift(found.ToFin())
            select doc).Bracket();

    [SupportedOSPlatform("macos")]
    private static Fin<Option<RhinoDoc>> Available(NSDocument model, string path) {
        NSDocumentController controller = NSDocumentController.SharedDocumentController;
        return controller.Documents.Any(open => open.Handle == model.Handle)
            ? Optional(RhinoDoc.OpenDocuments().SingleOrDefault(candidate => candidate.IsAvailable &&
                RhinoEtoApp.MainWindowForDocument(candidate)?.ControlObject is NSWindow window &&
                controller.DocumentForWindow(window)?.Handle == model.Handle))
            : Fault.Of(RhinoReason.Unreadable, path);
    }

    // --- [ARRIVALS]

    private static HostEvent<uint> Opening { get; } =
        Subscriptions.Merged(
            Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.NewDocument += h, static h => RhinoDoc.NewDocument -= h).Choose(static args => Some(args.DocumentSerialNumber)),
            Subscriptions.On<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocument += h, static h => RhinoDoc.EndOpenDocument -= h)
                .Choose(static args => Conversions.Present(!args.Merge && !args.Reference, args.DocumentSerialNumber)));

    public static HostEvent<uint> Arrived { get; } = Opening with {
        Raised = static (delivery, deliver) => Opening.Raised(delivery, deliver)
            >> IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(doc => deliver(doc.RuntimeSerialNumber))),
    };

    public static IO<Unit> Following(Func<RhinoDoc, IO<Unit>> follow)
        => from scope in IO.env
           from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
           let followed = fun((uint serial) => Products.Replace(follows, serial, IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial))).Bind(follow)).Scoped(scope))
           from arrived in Opening.Attach(followed)
           from opened in IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
           from started in Products.Each(opened.Map(doc => followed(doc.RuntimeSerialNumber)))
           from closed in Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.CloseDocument += h, static h => RhinoDoc.CloseDocument -= h)
               .Attach(args => Products.Clear(follows, args.DocumentSerialNumber).Scoped(scope))
           select unit;

    // --- [PROPERTIES]

    public static HostEvent<DocumentEventArgs> PropertiesChanged { get; } =
        Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.DocumentPropertiesChanged += h, static h => RhinoDoc.DocumentPropertiesChanged -= h);

    // --- [SCRIPTS]

    public static Fin<RhinoDoc> Scripted(RhinoDoc doc)
        => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber))
            .Bind(static open => (
                    Fault.Unless(!Command.InCommand() || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, Command.InCommand()),
                    Fault.Unless(!open.IsHeadless, RhinoReason.Unsupported, open.IsHeadless))
                .Apply((_, _) => open)
                .As());

    public static IO<Unit> RunScript(RhinoDoc doc, string script, bool echo, Option<string> display)
        => IO.lift(() => Scripted(doc)).Bind(open => Products.Accepted(() => RhinoApp.RunScript(open.RuntimeSerialNumber, script, Conversions.Unset(display), echo)));
}
