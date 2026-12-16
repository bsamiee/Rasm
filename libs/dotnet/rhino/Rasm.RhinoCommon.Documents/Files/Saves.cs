using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteState : uint {
    Idle = (uint)rhino_write_state.idle,
    Writing = (uint)rhino_write_state.writing,
    Succeeded = (uint)rhino_write_state.succeeded,
    Failed = (uint)rhino_write_state.failed,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record SaveDestination {
    public sealed record Document(FilePath Path) : SaveDestination;

    public sealed record Export(FilePath Path, Option<(Guid PlugIn, uint Index)> Format) : SaveDestination;

    public sealed record Template(FilePath Path) : SaveDestination;

    public sealed record Clipboard : SaveDestination;

    public sealed record Reported(string Path) : SaveDestination;

    internal bool Matches(FilePath target)
        => this switch {
            Document document => Same(target, document.Path),
            Export export => Same(target, export.Path),
            Template template => Same(target, template.Path),
            Reported reported => Same(target, reported.Path),
            Clipboard => false,
        };

    internal static bool Same(FilePath target, string path)
        => Path.IsPathFullyQualified(path)
            && string.Equals(target.To(), Path.GetFullPath(path), OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase);
}

public sealed record DocumentSave(
    uint Document, SaveDestination Destination, bool Automatic, bool Selected, bool Batch, Option<WriteState> State, Option<(uint Code, string Reason)> Failure) {

    // --- [READS]

    public static unsafe Option<DocumentSave> Of(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(_ => Native.Available
            ? Native.Rows<rhino_document_write, Fin<DocumentSave>>(
                    args, row => Fact(args.DocumentSerialNumber, row), rows => DocumentNative.rhino_document_write_read(args.DocumentSerialNumber, *rows))
                .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, args.DocumentSerialNumber)))
                .Bind(static fact => fact)
                .IfFail(_ => Reported(args.DocumentSerialNumber, args.FileName, args.ExportSelected))
            : Reported(args.DocumentSerialNumber, args.FileName, args.ExportSelected));

    private static DocumentSave Reported(uint serial, string path, bool selected)
        => new(serial, new SaveDestination.Reported(path), Automatic: false, selected, Batch: false, None, None);

    // --- [WRITES]

    internal static IO<FileWritten> Observed(RhinoDoc doc, FilePath path, IO<bool> write, Option<ObjectTarget> scope = default)
        => (from captured in atomIO(Option<DocumentSave>.None)
            from attached in DocumentEvents.Saved.In(doc).Within(save => captured
                .SwapIO(held => held || Conversions.Present(!save.Automatic && save.Destination.Matches(path), save))
                .Map(unit))
            from accepted in write
            from written in IO.lift(captured.Value.IfNone(() => Reported(doc.RuntimeSerialNumber, path, scope.IsSome)).Result(path, accepted))
            select written).Bracket();

    internal static unsafe IO<FileWritten> Written(
        RhinoDoc doc, FilePath target, FileWriteOptions options, (rhino_write_flags Stated, rhino_write_flags Values) flags)
        => IO.lift(() => Native.Sent(target, text => Native.Rows<rhino_file_write, Fin<FileWritten>>(
                    target,
                    row => Fact(doc.RuntimeSerialNumber, row.facts).Bind(facts => facts.Result(target, row.accepted)),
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
                .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, target)))
                .Bind(static written => written)));

    private Fin<FileWritten> Result(FilePath path, bool accepted)
        => Fault.Unless(accepted && !State.Exists(static state => state is WriteState.Failed) && Failure.IsNone, RhinoReason.Unwritable, this)
            .Map(_ => new FileWritten(path, Some(this)));

    private static Fin<DocumentSave> Fact(uint document, rhino_document_write row)
        => from destination in Conversions.Known(row.destination)
           from state in Conversions.Known((WriteState)row.state)
           let text = Native.Text(row.path)
           let path = FilePath.From(text).ToOption()
           select new DocumentSave(
               document,
               (destination switch {
                   rhino_write_destination.document => path.Map<SaveDestination>(static file => new SaveDestination.Document(file)),
                   rhino_write_destination.export => path.Map<SaveDestination>(file => new SaveDestination.Export(file,
                       Conversions.Present(row.file_type).Map(plugIn => (PlugIn: plugIn, Index: row.file_type_index)))),
                   rhino_write_destination.template => path.Map<SaveDestination>(static file => new SaveDestination.Template(file)),
                   rhino_write_destination.clipboard => Some<SaveDestination>(new SaveDestination.Clipboard()),
               }).IfNone(() => new SaveDestination.Reported(text)),
               Automatic: row.autosave,
               Selected: row.selected,
               Batch: row.batch,
               Some(state),
               Conversions.Present(row.failure is not 0, (Code: row.failure, Reason: Native.Text(row.reason))));
}
