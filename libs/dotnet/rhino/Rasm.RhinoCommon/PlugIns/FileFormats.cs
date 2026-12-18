using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileFormat<TOptions>(string Description, IterableNE<FileExtension> Extensions, Func<FileRun<TOptions>, IO<Unit>> Run) where TOptions : class {
    public Option<HostView.Dialog> Options { get; init; }

    public Fin<PlugInFormat> Format<TSettings>(DictionaryCodec<TSettings> codec, TSettings settings, Option<FileExtension> extension = default)
        => from chosen in extension.Match(
               Some: requested => toSeq(Extensions).Find(item => string.Equals(item.To(), requested.To(), StringComparison.OrdinalIgnoreCase))
                   .ToFin(Fault.Of(RhinoReason.Mismatched, requested)),
               None: () => Extensions.Head)
           from options in codec.ToDictionary(settings)
           select new PlugInFormat(chosen, options);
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
                Envelope<TSettings, ArchivableDictionary>.Decoded { Value: var value } => Fin.Succ(value),
                Envelope<TSettings, ArchivableDictionary>.Absent => fallback,
                Envelope<TSettings, ArchivableDictionary>.Newer { Raw: var raw } => codec.Refusal(raw),
            });
}

public sealed record FileDefinition<TOptions> where TOptions : class {
    public required PlugInDefinition PlugIn { get; init; }
    public required IterableNE<FileFormat<TOptions>> Formats { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FileTypes<TOptions>(Seq<FileFormat<TOptions>> formats) where TOptions : class {
    private readonly Atom<(HashMap<int, FileFormat<TOptions>> Files, HashMap<(string Description, string Extension), HostView.Dialog> Dialogs)> _listed =
        Atom((HashMap<int, FileFormat<TOptions>>(), HashMap<(string, string), HostView.Dialog>()));

    internal Seq<HostView> Dialogs { get; } = formats.Choose(static format => format.Options.Map(static HostView (dialog) => dialog)).Strict();

    internal FileTypeList AddFileTypes()
        => Session.Run(
            from list in IO.lift(static () => new FileTypeList())
            from added in formats.MapM(format => IO.lift(() => {
                string description = LocalText.Of(format.Description).Local;
                Seq<FileExtension> extensions = toSeq(format.Extensions).Strict();
                int index = list.AddFileType(description, extensions.Map(static extension => extension.To()), format.Options.IsSome);
                return Conversions.Present(index).ToFin(Fault.Of(RhinoReason.Declined, description))
                    .Map(id => (Index: id, Format: format, Description: description, Extensions: extensions));
            }))
            let dialogs = added.Bind(row => row.Format.Options.ToSeq().Bind(dialog => row.Extensions.Map(extension =>
                (Key: (row.Description, extension.Name.ToUpperInvariant()), Value: dialog))))
            from unique in IO.lift(Conversions.Unique(dialogs, static row => row.Key))
            let catalog = (toHashMap(added.Map(static row => (row.Index, row.Format))), toHashMap(unique))
            from published in _listed.SwapIO(_ => catalog)
            select list,
            $"{nameof(FileTypeList)}.{nameof(FileTypeList.AddFileType)}")
            .IfFail(_ => ignore(_listed.Swap(static _ => default)).Return(new FileTypeList()));

    internal WriteFileResult Run(string filename, int index, RhinoDoc doc, TOptions options, Func<string, string> tableName)
        => Session.Run(
            (from format in IO.lift(_listed.Value.Files.Find(index).ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
             from path in IO.lift(FilePath.From(filename))
             from ran in format.Run(new FileRun<TOptions>(path, doc, options, tableName))
             select WriteFileResult.Success)
                | @catch(static error => error.IsCancellation, static _ => IO.pure(WriteFileResult.Cancel)),
            $"{nameof(FileFormat<>)}.{nameof(FileFormat<>.Run)}").IfFail(WriteFileResult.Failure);

    internal void DisplayOptionsDialog(string description, string extension)
        => ignore(Session.Run(
            (from wanted in IO.lift(extension.StartsWith('.') ? FileExtension.From(extension) : FileExtension.Named(extension))
             from dialog in IO.lift(_listed.Value.Dialogs.Find((description, wanted.Name.ToUpperInvariant())).ToFin(Fault.Of(RhinoReason.Missing, (description, extension))))
             from shown in new DocumentSource.Active().Use(dialog.Ask)
             select unit)
                | @catch(static error => error.IsCancellation, static _ => unitIO),
            $"{nameof(HostView.Dialog)}.{nameof(HostView.Dialog.Ask)}"));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static (PlugInBody PlugIn, Func<FileReadOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile) Import<TDefinition>(
        FileImportPlugIn host, HostMembers members, Func<RhinoDoc, string, string> makeReferenceTableName, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileDefinition<FileReadOptions> definition = TDefinition.Definition;
        FileTypes<FileReadOptions> types = new(toSeq(definition.Formats).Strict());
        return (new(host, typeof(TDefinition).Assembly, definition.PlugIn with { Views = definition.PlugIn.Views + types.Dialogs }, members, registered),
            _ => types.AddFileTypes(), (_, description, extension) => types.DisplayOptionsDialog(description, extension),
            (filename, index, doc, options) => types.Run(filename, index, doc, options, name => makeReferenceTableName(doc, name)) is WriteFileResult.Success);
    }

    public static (PlugInBody PlugIn, Func<FileWriteOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        bool ShouldDisplayOptionsDialog, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile) Export<TDefinition>(
        FileExportPlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileDefinition<FileWriteOptions> definition = TDefinition.Definition;
        FileTypes<FileWriteOptions> types = new(toSeq(definition.Formats).Strict());
        return (new(host, typeof(TDefinition).Assembly, definition.PlugIn with { Views = definition.PlugIn.Views + types.Dialogs }, members, registered),
            _ => types.AddFileTypes(), (_, description, extension) => types.DisplayOptionsDialog(description, extension), !types.Dialogs.IsEmpty,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, identity));
    }
}
