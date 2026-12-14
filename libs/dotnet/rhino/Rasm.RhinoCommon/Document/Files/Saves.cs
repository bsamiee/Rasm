using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Document.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteState {
    Idle = (int)rasm_rhino_write_state.idle,
    Writing = (int)rasm_rhino_write_state.writing,
    Succeeded = (int)rasm_rhino_write_state.succeeded,
    Failed = (int)rasm_rhino_write_state.failed,
}

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSaves {

    // --- [EVENTS]

    public static HostEvent<DocumentSave> Saving { get; } =
        Subscriptions.On<DocumentSaveEventArgs>(static handler => RhinoDoc.BeginSaveDocument += handler, static handler => RhinoDoc.BeginSaveDocument -= handler)
            .Choose(Save);

    public static HostEvent<DocumentSave> Saved { get; } =
        Subscriptions.On<DocumentSaveEventArgs>(static handler => RhinoDoc.EndSaveDocument += handler, static handler => RhinoDoc.EndSaveDocument -= handler)
            .Choose(Save);

    private static Option<DocumentSave> Save(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(doc => (Native.Available ? NativeSave(doc, args.FileName).ToOption() : None)
            .IfNone(() => new(doc, new SaveDestination.Reported(args.FileName), Automatic: false, args.ExportSelected, Batch: false, None, None)));

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<DocumentSave> NativeSave(RhinoDoc doc, string reported) {
        using StringWrapper path = new();
        using StringWrapper reason = new();
        return Native.Invoke<rasm_rhino_document_write>(doc.RuntimeSerialNumber, (_, data) =>
            NativeMethods.rasm_rhino_document_write_read(doc.RuntimeSerialNumber, (void*)path.NonConstPointer, (void*)reason.NonConstPointer, data))
            .Map(facts => WriteFacts(doc, reported, facts, path, reason));
    }

    // --- [WRITES]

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
}
