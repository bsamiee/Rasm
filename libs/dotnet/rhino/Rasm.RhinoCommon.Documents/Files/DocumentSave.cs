using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteState {
    Idle = (int)rhino_write_state.idle,
    Writing = (int)rhino_write_state.writing,
    Succeeded = (int)rhino_write_state.succeeded,
    Failed = (int)rhino_write_state.failed,
}

public enum SaveDestination {
    Document = (int)rhino_write_destination.document,
    Export = (int)rhino_write_destination.export,
    Template = (int)rhino_write_destination.template,
    Clipboard = (int)rhino_write_destination.clipboard,
}

public sealed record DocumentSave(uint Document, Option<FilePath> Path) {
    public Option<SaveDestination> Destination { get; init; }

    public Option<(Guid PlugIn, uint Index)> Format { get; init; }

    public Option<WriteState> State { get; init; }

    public bool Automatic { get; init; }

    public bool Selected { get; init; }

    public bool Batch { get; init; }

    public Option<(uint Code, string Reason)> Failure { get; init; }

    // --- [READS]

    public static unsafe Option<DocumentSave> Of(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(doc => Native.Available
            ? Native.Rows<rhino_document_write, Fin<DocumentSave>>(
                    args, row => Fact(args.DocumentSerialNumber, row), rows => DocumentNative.rhino_document_write_read(args.DocumentSerialNumber, *rows))
                .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, args.DocumentSerialNumber)))
                .Bind(static fact => fact)
                .IfFail(_ => Reported(doc, args))
            : Reported(doc, args));

    private static DocumentSave Reported(RhinoDoc doc, DocumentSaveEventArgs args) {
        Option<FilePath> path = FilePath.From(args.FileName).ToOption();
        Option<FilePath> own = Conversions.Present(doc.Path).Bind(static held => FilePath.From(held).ToOption());
        return new(doc.RuntimeSerialNumber, path) {
            Destination = Conversions.Present(!args.ExportSelected && path.IsSome && path == own, SaveDestination.Document),
            Selected = args.ExportSelected,
        };
    }

    private static Fin<DocumentSave> Fact(uint document, rhino_document_write row)
        => (Conversions.Known(row.destination), Conversions.Known(row.state))
            .Apply((destination, state) => new DocumentSave(document, FilePath.From(Native.Text(row.path)).ToOption()) {
                Destination = Some((SaveDestination)destination),
                Format = Conversions.Present(row.file_type).Map(plugIn => (PlugIn: plugIn, Index: row.file_type_index)),
                State = Some((WriteState)state),
                Automatic = row.autosave,
                Selected = row.selected,
                Batch = row.batch,
                Failure = Conversions.Present(row.failure is not 0, (Code: row.failure, Reason: Native.Text(row.reason))),
            }).As();

    // --- [WRITES]

    internal static IO<DocumentSave> Written(
        RhinoDoc doc, FilePath path, DocumentFile file, Func<FileWriteOptions, Fin<(rhino_write_flags Stated, rhino_write_flags Values)>> state)
        => (from options in use(() => new FileWriteOptions {
            SuppressDialogBoxes = !file.Dialogs,
            AllowUserInterfaceWithHeadlessDocument = file.Dialogs,
            UpdateDocumentPath = file.Saves,
        })
            from flags in IO.lift(() => state(options))
            from written in IO.lift(() => Native.Available
                ? Sent(doc, path, options, flags)
                : Fault.Unless(doc.WriteFile(path, options), RhinoReason.Unwritable, path).Map(_ => Succeeded(doc, path, file)))
            select written).Bracket();

    internal static DocumentSave Succeeded(RhinoDoc doc, FilePath path, DocumentFile file)
        => new(doc.RuntimeSerialNumber, path) {
            Destination = Some(file.Saves ? SaveDestination.Document : SaveDestination.Export),
            State = Some(WriteState.Succeeded),
            Batch = !file.Dialogs,
        };

    private static unsafe Fin<DocumentSave> Sent(RhinoDoc doc, FilePath path, FileWriteOptions options, (rhino_write_flags Stated, rhino_write_flags Values) flags)
        => Native.Sent(path, text => Native.Rows<rhino_file_write, Fin<DocumentSave>>(
                path,
                row => Fact(doc.RuntimeSerialNumber, row.facts).Bind(save => row.facts.canceled
                    ? Errors.Cancelled
                    : Fault.Unless(row.accepted && save.State != Some(WriteState.Failed) && save.Failure.IsNone, RhinoReason.Unwritable, save).Map(_ => save)),
                rows => {
                    rhino_write_request request = new() {
                        options = (void*)Interop.FileWriteOptionsConstPointer(options),
                        target = text,
                        stated = flags.Stated,
                        values = flags.Values,
                        document = doc.RuntimeSerialNumber,
                    };
                    return DocumentNative.rhino_document_file_write(&request, *rows);
                },
                options)
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, path)))
            .Bind(static written => written));
}
