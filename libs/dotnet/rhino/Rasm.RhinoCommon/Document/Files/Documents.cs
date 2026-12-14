using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;
using Rhino.UI;

namespace Rasm.RhinoCommon.Document.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteState {
    Idle = (int)rasm_rhino_write_state.idle,
    Writing = (int)rasm_rhino_write_state.writing,
    Succeeded = (int)rasm_rhino_write_state.succeeded,
    Failed = (int)rasm_rhino_write_state.failed,
}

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

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SaveDestination {
    public sealed record Document(string Path) : SaveDestination;

    public sealed record Export(string Path, Option<ExportFormat> Format) : SaveDestination;

    public sealed record Template(string Path) : SaveDestination;

    public sealed record Clipboard() : SaveDestination;

    public sealed record Reported(string Path) : SaveDestination;

    internal Option<string> FilePath => Switch(
        document: static save => Some(save.Path),
        export: static save => Some(save.Path),
        template: static save => Some(save.Path),
        clipboard: static _ => Option<string>.None,
        reported: static save => Some(save.Path));
}

public sealed record ExportFormat(Guid PlugInId, uint Index);

public sealed record WriteFailure(uint Code, string Description);

public sealed record DocumentSave(
    RhinoDoc Document, SaveDestination Destination, bool Automatic, bool Selected, bool Batch, Option<WriteState> State, Option<WriteFailure> Failure);

// --- [SERVICES] ------------------------------------------------------------------------

internal static unsafe class DocumentRows {
    internal static Fin<T> Read<T>(object subject, Func<nint, rasm_rhino_status> entry) where T : notnull {
        StrongBox<Fin<T>> result = new();
        using GCHandle<StrongBox<Fin<T>>> retained = new(result);
        return entry(GCHandle<StrongBox<Fin<T>>>.ToIntPtr(retained)).ToFin(subject, unit).Bind(_ => result.Value ?? Fault.Of(RhinoReason.Missing, subject));
    }

    internal static void Receive<T>(void* context, Func<T> decode) where T : notnull
        => GCHandle<StrongBox<Fin<T>>>.FromIntPtr((nint)context).Target.Value = Try.lift(decode).Run();

    internal static Fin<Seq<T>> Rows<TRow, T>(object subject, Func<Seq<TRow>, Seq<T>> decode, Func<nint, rasm_rhino_status> entry) where TRow : unmanaged {
        StrongBox<Fin<Seq<T>>> result = new(Fault.Of(RhinoReason.Missing, subject));
        using GCHandle<Action<nint, nuint>> retained = new((rows, count) =>
            result.Value = Try.lift(() => decode(LanguageExt.Seq.createRange(new ReadOnlySpan<TRow>((void*)rows, checked((int)count)))).Strict()).Run());
        return entry(GCHandle<Action<nint, nuint>>.ToIntPtr(retained)).ToFin(subject, unit).Bind(_ => result.Value!);
    }

    internal static void Deliver(void* context, void* rows, nuint count) => GCHandle<Action<nint, nuint>>.FromIntPtr((nint)context).Target((nint)rows, count);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    internal static void Delivered(void* context, void* rows, nuint count) => Deliver(context, rows, count);

    internal static string Text(rasm_rhino_document_text value) => value.count is 0 ? "" : new((char*)value.units, 0, checked((int)value.count));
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
            from updated in Subscriptions.Inline<DocumentOpenEventArgs>(
                static handler => RhinoDoc.EndOpenDocumentInitialViewUpdate += handler,
                static handler => RhinoDoc.EndOpenDocumentInitialViewUpdate -= handler).Attach(_ => changed)
            from removed in Subscriptions.Inline<DocumentEventArgs>(
                static handler => RhinoDoc.CloseDocument += handler,
                static handler => RhinoDoc.CloseDocument -= handler).Attach(_ => changed)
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

    private static readonly HostEvent<uint> s_opening =
        Subscriptions.Merged(
            Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.NewDocument += h, static h => RhinoDoc.NewDocument -= h).Choose(static args => Some(args.DocumentSerialNumber)),
            Subscriptions.On<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocument += h, static h => RhinoDoc.EndOpenDocument -= h)
                .Choose(static args => Conversions.Present(!args.Merge && !args.Reference, args.DocumentSerialNumber)));

    public static readonly HostEvent<uint> Arrived = s_opening with {
        Attach = static deliver =>
            from attached in s_opening.Attach(deliver)
            from opened in IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
            from delivered in Products.Each(opened.Map(doc => IO.pure(doc.RuntimeSerialNumber).Bind(deliver)))
            select unit,
    };

    public static IO<Unit> Following(Func<RhinoDoc, IO<Unit>> follow)
        => from scope in IO.env
           from follows in IO.lift(static () => Ref(HashMap<uint, Owned<Unit>>()))
           from arrived in Arrived.Attach(serial => Products.Replace(follows, serial, IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial))).Bind(follow)).Scoped(scope))
           from closed in Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.CloseDocument += h, static h => RhinoDoc.CloseDocument -= h)
               .Attach(args => Products.Clear(follows, args.DocumentSerialNumber).Scoped(scope))
           select unit;

    // --- [PROPERTIES]

    public static readonly HostEvent<DocumentEventArgs> PropertiesChanged =
        Subscriptions.On<DocumentEventArgs>(static h => RhinoDoc.DocumentPropertiesChanged += h, static h => RhinoDoc.DocumentPropertiesChanged -= h);

    // --- [WRITES]

    public static HostEvent<DocumentSave> Saving { get; } =
        Subscriptions.Inline<DocumentSaveEventArgs>(static handler => RhinoDoc.BeginSaveDocument += handler, static handler => RhinoDoc.BeginSaveDocument -= handler)
            .Choose(Save);

    public static HostEvent<DocumentSave> Saved { get; } =
        Subscriptions.Inline<DocumentSaveEventArgs>(static handler => RhinoDoc.EndSaveDocument += handler, static handler => RhinoDoc.EndSaveDocument -= handler)
            .Choose(Save);

    private static Option<DocumentSave> Save(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(doc => (OperatingSystem.IsMacOSVersionAtLeast(27) ? NativeSave(doc, args.FileName).ToOption() : None)
            .IfNone(() => new(doc, new SaveDestination.Reported(args.FileName), Automatic: false, args.ExportSelected, Batch: false, None, None)));

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<DocumentSave> NativeSave(RhinoDoc doc, string reported) {
        using StringWrapper path = new();
        using StringWrapper reason = new();
        return Native.Invoke<rasm_rhino_document_write>(doc.RuntimeSerialNumber, (_, data) =>
            NativeMethods.rasm_rhino_document_write_read(doc.RuntimeSerialNumber, (void*)path.NonConstPointer, (void*)reason.NonConstPointer, data))
            .Map(facts => WriteFacts(doc, reported, facts, path, reason));
    }

    [SupportedOSPlatform("macos")]
    internal static unsafe IO<(bool Accepted, DocumentSave Facts)> RunWrite(RhinoDoc doc, string target, FileWriteOptions options)
        => IO.lift(() => {
            using StringWrapper requested = new(target);
            using StringWrapper path = new();
            using StringWrapper reason = new();
            Fin<rasm_rhino_document_written> written = Native.Invoke<rasm_rhino_document_written>(target, (_, result) => NativeMethods.rasm_rhino_document_file_write(
                doc.RuntimeSerialNumber, (void*)requested.ConstPointer, (void*)ConstPointer(options, syncDictionary: true), (void*)path.NonConstPointer, (void*)reason.NonConstPointer, result));
            GC.KeepAlive(options);
            return written.Map(held => (held.accepted is not 0, WriteFacts(doc, target, held.facts, path, reason)));
        }).OnUiThread();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(FileWriteOptions options, bool syncDictionary);

    private static DocumentSave WriteFacts(RhinoDoc doc, string reported, rasm_rhino_document_write facts, StringWrapper path, StringWrapper reason) {
        string destination = Conversions.Present(path.ToString()).IfNone(reported);
        return new DocumentSave(doc, facts.destination switch {
            rasm_rhino_write_destination.document => new SaveDestination.Document(destination),
            rasm_rhino_write_destination.export => new SaveDestination.Export(destination,
                Conversions.Present(facts.file_type).Map(id => new ExportFormat(id, facts.file_type_index))),
            rasm_rhino_write_destination.template => new SaveDestination.Template(destination),
            rasm_rhino_write_destination.clipboard => new SaveDestination.Clipboard(),
        }, facts.autosave is not 0, facts.selected is not 0, facts.batch is not 0, Some((WriteState)facts.state),
            facts.failure is 0 ? None : Some(new WriteFailure(facts.failure, reason.ToString())));
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<(int RecordsRemoved, nuint RemainingBytes)> CullUndo(RhinoDoc doc, uint minimum, nuint memoryBudget)
        => Native.Call<rasm_rhino_undo_cull>(doc.RuntimeSerialNumber, (_, result) =>
            NativeMethods.rasm_rhino_document_undo_cull(doc.RuntimeSerialNumber, minimum, memoryBudget, result))
            .Map(static result => (result.records_removed, result.remaining_bytes));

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
