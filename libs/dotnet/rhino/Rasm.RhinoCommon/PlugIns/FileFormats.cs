using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileFormat<TOptions>(string Description, IterableNE<FileExtension> Extensions, Func<FileRun<TOptions>, IO<Unit>> Run) where TOptions : class {
    public Option<HostView.Dialog> Options { get; init; }

    public Fin<PlugInFormat> Format<TSettings>(DictionaryCodec<TSettings> codec, TSettings settings)
        => codec.ToDictionary(settings).Map(options => new PlugInFormat(Extensions.Head, options));
}

public sealed record FileRun<TOptions>(FilePath Path, RhinoDoc Document, TOptions Options, Func<string, string> TableName) where TOptions : class {
    public Fin<TSettings> Settings<TSettings>(DictionaryCodec<TSettings> codec, TSettings fallback)
        => (Options switch {
            FileReadOptions read => Fin.Succ(read.OptionsDictionary),
            FileWriteOptions write => write.OptionsDictionary,
            _ => Fault.Of(RhinoReason.Mismatched, (Options.GetType(), typeof(ArchivableDictionary))),
        })
            .Bind(codec.FromDictionary)
            .Bind(stored => stored switch {
                StoredRecord<TSettings>.Decoded { Value: var value } => Fin.Succ(value),
                StoredRecord<TSettings>.Absent => fallback,
                StoredRecord<TSettings>.Newer { Raw: var raw } => codec.Refusal(raw),
            });
}

public sealed record FileDefinition<TOptions> where TOptions : class {
    public required PlugInDefinition PlugIn { get; init; }
    public required IterableNE<FileFormat<TOptions>> Formats { get; init; }

    internal Seq<HostView> Dialogs => toSeq(Formats).Choose(static format => format.Options.Map(static HostView (dialog) => dialog));

    internal FileTypeList Listed(Atom<Seq<(int Index, string Description, FileFormat<TOptions> Format)>> rows)
        => Session.Run(
                from list in IO.lift(static () => new FileTypeList())
                from added in Products.Each(toSeq(Formats).Map((format, position) => IO.lift(() => LocalText.Of(format.Description).Local).Bind(description =>
                    IO.lift(() => list.AddFileType(description, format.Extensions.Map(static extension => extension.To()), format.Options.IsSome) switch {
                        >= 0 and var index => Fin.Succ((Index: index, Description: description, Format: format)),
                        _ => Fault.Of(RhinoReason.Declined, format.Description, position),
                    }))))
                from recorded in rows.SwapIO(_ => added)
                select list,
                $"{nameof(FileTypeList)}.{nameof(FileTypeList.AddFileType)}")
            .IfFail(static _ => new FileTypeList());

    internal T Ran<T>(Seq<(int Index, string Description, FileFormat<TOptions> Format)> rows, int index, string path, Func<FilePath, FileRun<TOptions>> run, (T Done, T Cancelled, T Failed) answers)
        => Session.Run(
                (from format in IO.lift(() => rows.Find(row => row.Index == index).Map(static row => row.Format).ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
                 from file in IO.lift(FilePath.From(path))
                 from ran in format.Run(run(file))
                 select answers.Done)
                    | @catch(static error => error.Is(Errors.Cancelled), _ => IO.pure(answers.Cancelled)),
                $"{nameof(FileFormat<>)}.{nameof(FileFormat<>.Run)}")
            .IfFail(_ => answers.Failed);

    internal void Shown(Seq<(int Index, string Description, FileFormat<TOptions> Format)> rows, string description, string extension)
        => ignore(Session.Run(
            (from wanted in IO.lift(FileExtension.From($".{extension}"))
             from dialog in IO.lift(() => rows.Find(row => string.Equals(row.Description, description, StringComparison.Ordinal) && row.Format.Extensions.Exists(held => held == wanted))
                 .Bind(static row => row.Format.Options)
                 .ToFin(Fault.Of(RhinoReason.Missing, (description, extension))))
             from shown in new DocumentSource.Active().Use(dialog.Ask)
             select unit)
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(unit)),
            $"{nameof(HostView.Dialog)}.{nameof(HostView.Dialog.Ask)}"));
}

public sealed record ImportHost(Func<RhinoDoc, string, string> MakeReferenceTableName);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ImportMembers {
    private readonly FileDefinition<FileReadOptions> _definition;
    private readonly ImportHost _import;
    private readonly Atom<Seq<(int Index, string Description, FileFormat<FileReadOptions> Format)>> _rows = Atom(Seq<(int Index, string Description, FileFormat<FileReadOptions> Format)>());

    internal ImportMembers(FileDefinition<FileReadOptions> definition, ImportHost import) => (_definition, _import) = (definition, import);

    public FileTypeList AddFileTypes(FileReadOptions _) => _definition.Listed(_rows);

    public bool ReadFile(string filename, int index, RhinoDoc doc, FileReadOptions options)
        => _definition.Ran(_rows.Value, index, filename, path => new FileRun<FileReadOptions>(path, doc, options, name => _import.MakeReferenceTableName(doc, name)), (Done: true, Cancelled: false, Failed: false));

    public void DisplayOptionsDialog(nint _, string description, string extension) => _definition.Shown(_rows.Value, description, extension);
}

public sealed class ExportMembers {
    private readonly FileDefinition<FileWriteOptions> _definition;
    private readonly Atom<Seq<(int Index, string Description, FileFormat<FileWriteOptions> Format)>> _rows = Atom(Seq<(int Index, string Description, FileFormat<FileWriteOptions> Format)>());

    internal ExportMembers(FileDefinition<FileWriteOptions> definition) => _definition = definition;

    public bool ShouldDisplayOptionsDialog => _definition.Formats.Exists(static format => format.Options.IsSome);

    public FileTypeList AddFileTypes(FileWriteOptions _) => _definition.Listed(_rows);

    public WriteFileResult WriteFile(string filename, int index, RhinoDoc doc, FileWriteOptions options)
        => _definition.Ran(_rows.Value, index, filename, path => new FileRun<FileWriteOptions>(path, doc, options, identity), (Done: WriteFileResult.Success, Cancelled: WriteFileResult.Cancel, Failed: WriteFileResult.Failure));

    public void DisplayOptionsDialog(nint _, string description, string extension) => _definition.Shown(_rows.Value, description, extension);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static (PlugInBody PlugIn, ImportMembers Formats) Import<TDefinition>(FileImportPlugIn host, HostMembers members, ImportHost import, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileDefinition<FileReadOptions> definition = TDefinition.Definition;
        return (new(host, typeof(TDefinition).Assembly, definition.PlugIn, definition.Dialogs, members, registered), new(definition, import));
    }

    public static (PlugInBody PlugIn, ExportMembers Formats) Export<TDefinition>(FileExportPlugIn host, HostMembers members, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileDefinition<FileWriteOptions> definition = TDefinition.Definition;
        return (new(host, typeof(TDefinition).Assembly, definition.PlugIn, definition.Dialogs, members, registered), new(definition));
    }
}
