using System.Runtime.InteropServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record SaveDestination {
    private const int DarwinCaseSensitive = 11;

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

    internal static bool Same(FilePath target, string path) {
        if (!Path.IsPathFullyQualified(path)) return false;
        string left = Canonical(target.To());
        string right = Canonical(Path.GetFullPath(path));
        StringComparison comparison = OperatingSystem.IsWindows()
            ? StringComparison.OrdinalIgnoreCase
            : OperatingSystem.IsMacOS()
                ? PathConf(ExistingAncestor(left), DarwinCaseSensitive) > 0 ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase
                : StringComparison.Ordinal;
        return string.Equals(left, right, comparison);
    }

    private static string Canonical(string full, int depth = 0) {
        if (depth > 40) return full;
        string normalized = Path.GetPathRoot(full) is { } root && string.Equals(full, root, StringComparison.Ordinal)
            ? full
            : Path.TrimEndingDirectorySeparator(full);
        if (Path.GetDirectoryName(normalized) is not { Length: > 0 } parent || string.Equals(parent, normalized, StringComparison.Ordinal))
            return normalized;
        string candidate = Path.Join(Canonical(parent, depth), Path.GetFileName(normalized));
        string? resolved = Try.lift(() => File.Exists(candidate)
                ? File.ResolveLinkTarget(candidate, returnFinalTarget: true)?.FullName
                : Directory.Exists(candidate)
                    ? Directory.ResolveLinkTarget(candidate, returnFinalTarget: true)?.FullName
                    : null)
            .Run()
            .IfFail(static _ => null);
        return resolved is { } target ? Canonical(target, depth + 1) : candidate;
    }

    private static string ExistingAncestor(string path)
        => File.Exists(path) || Directory.Exists(path)
            ? path
            : Path.GetDirectoryName(path) is { Length: > 0 } parent && !string.Equals(parent, path, StringComparison.Ordinal)
                ? ExistingAncestor(parent)
                : "/";

    [LibraryImport("libc", EntryPoint = "pathconf", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint PathConf(string path, int name);
}

public sealed record DocumentSave(
    uint Document, SaveDestination Destination, bool Automatic, bool Selected, bool Batch, Option<WriteState> State, Option<(uint Code, string Reason)> Failure) {

    // --- [READS]

    public static unsafe Option<DocumentSave> Of(DocumentSaveEventArgs args)
        => Optional(args.Document).Map(doc => Native.Available
            ? Native.Rows<rhino_document_write, Fin<DocumentSave>>(
                    args, row => Fact(args.DocumentSerialNumber, row), rows => DocumentNative.rhino_document_write_read(args.DocumentSerialNumber, *rows))
                .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, args.DocumentSerialNumber)))
                .Bind(static fact => fact)
                .IfFail(_ => Reported(doc, args.FileName, args.ExportSelected))
            : Reported(doc, args.FileName, args.ExportSelected));

    private static DocumentSave Reported(RhinoDoc doc, string path, bool selected, bool template = false, bool batch = false) {
        Option<FilePath> file = FilePath.From(path).ToOption();
        SaveDestination destination = file.Bind(held =>
                template
                    ? Some<SaveDestination>(new SaveDestination.Template(held))
                    : !selected && FileTypeRow.Accepts([ModelFormat.Extension], held) && Conversions.Present(doc.Path).Exists(own => SaveDestination.Same(held, own))
                        ? Some<SaveDestination>(new SaveDestination.Document(held))
                        : None)
            .IfNone(() => new SaveDestination.Reported(path));
        return new(doc.RuntimeSerialNumber, destination, Automatic: false, selected, Batch: batch, None, None);
    }

    // --- [WRITES]

    internal static IO<FileWritten> Observed(
        RhinoDoc doc, FilePath path, IO<bool> write, Option<ObjectTarget> scope = default, Option<FileWriteOptions> options = default, bool template = false)
        => atomIO(Option<DocumentSave>.None).Bind(captured =>
            DocumentEvents.Saved.In(doc).Subscribe(save => {
                Option<DocumentSave> matching = Conversions.Present(!save.Automatic && save.Destination.Matches(path), save);
                captured.Swap(held => held || matching);
            })
                >> write.Bind(accepted => captured.ValueIO.Bind(held => {
                    bool isTemplate = template || options.Exists(static heldOptions => heldOptions.WriteAsTemplate);
                    bool isBatch = options.Exists(static heldOptions => heldOptions.SuppressDialogBoxes);
                    DocumentSave classified = held.Match(
                        Some: seen => seen.Destination is SaveDestination.Reported
                            ? seen with {
                                Destination = isTemplate
                                    ? new SaveDestination.Template(path)
                                    : !seen.Selected && FileTypeRow.Accepts([ModelFormat.Extension], path) && Conversions.Present(doc.Path).Exists(own => SaveDestination.Same(path, own))
                                        ? new SaveDestination.Document(path)
                                        : seen.Destination,
                                Batch = seen.Batch || isBatch,
                            }
                            : seen,
                        None: () => Reported(doc, path, scope.IsSome, isTemplate, isBatch));
                    return IO.lift(classified.Result(path, accepted));
                })))
            .Bracket();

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
           from state in Conversions.Known(row.state).Map(static held => (WriteState)held)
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
