using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteState : uint {
    Idle = (uint)rasm_rhino_write_state.idle,
    Writing = (uint)rasm_rhino_write_state.writing,
    Succeeded = (uint)rasm_rhino_write_state.succeeded,
    Failed = (uint)rasm_rhino_write_state.failed,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record SaveDestination {
    public sealed record Document(FilePath Path) : SaveDestination;

    public sealed record Export(FilePath Path, Option<(Guid PlugIn, uint Index)> Format) : SaveDestination;

    public sealed record Template(FilePath Path) : SaveDestination;

    public sealed record Clipboard : SaveDestination;

    public sealed record Reported(string Path) : SaveDestination;
}

public sealed record DocumentSave(
    uint Document, SaveDestination Destination, bool Automatic, bool Selected, bool Batch, Option<WriteState> State, Option<(uint Code, string Reason)> Failure) {

    // --- [READS]

    public static unsafe Option<DocumentSave> Of(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(_ => Native.Rows<rasm_rhino_document_write, DocumentSave>(
                args, row => Fact(args.DocumentSerialNumber, row), rows => DocumentNative.rasm_rhino_document_write_read(args.DocumentSerialNumber, *rows))
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, args.DocumentSerialNumber)))
            .IfFail(_ => new DocumentSave(
                args.DocumentSerialNumber, new SaveDestination.Reported(args.FileName), Automatic: false, args.ExportSelected, Batch: false, None, None)));

    // --- [WRITES]

    internal static unsafe IO<(bool Accepted, DocumentSave Facts)> Written(
        RhinoDoc doc, FilePath target, FileWriteOptions options, (rasm_rhino_write_flags Stated, rasm_rhino_write_flags Values) flags)
        => IO.lift(() => Native.Sent(target, text => Native.Rows<rasm_rhino_document_write, (bool Accepted, DocumentSave Facts)>(
                    target,
                    row => (row.accepted is not 0, Fact(doc.RuntimeSerialNumber, row)),
                    rows => {
                        rasm_rhino_write_request request = new() {
                            options = (void*)Interop.FileWriteOptionsConstPointer(options),
                            target = text,
                            stated = flags.Stated,
                            values = flags.Values,
                            document = doc.RuntimeSerialNumber,
                        };
                        return DocumentNative.rasm_rhino_document_file_write(&request, *rows);
                    },
                    options)
                .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, target)))))
            .OnMainThread;

    private static DocumentSave Fact(uint document, rasm_rhino_document_write row)
        => new(
            document,
            (row.destination, Native.Text(row.path)) switch {
                (rasm_rhino_write_destination.clipboard, _) => new SaveDestination.Clipboard(),
                (var kind, var text) => FilePath.From(text).Match<SaveDestination>(
                    Succ: path => kind switch {
                        rasm_rhino_write_destination.document => new SaveDestination.Document(path),
                        rasm_rhino_write_destination.export => new SaveDestination.Export(
                            path, Conversions.Present(row.file_type).Map(plugIn => (PlugIn: plugIn, Index: row.file_type_index))),
                        rasm_rhino_write_destination.template => new SaveDestination.Template(path),
                        rasm_rhino_write_destination.clipboard => new SaveDestination.Clipboard(),
                    },
                    Fail: _ => new SaveDestination.Reported(text)),
            },
            Automatic: row.autosave is not 0,
            Selected: row.selected is not 0,
            Batch: row.batch is not 0,
            Some((WriteState)row.state),
            Conversions.Present(row.failure is not 0, (Code: row.failure, Reason: Native.Text(row.reason))));
}
