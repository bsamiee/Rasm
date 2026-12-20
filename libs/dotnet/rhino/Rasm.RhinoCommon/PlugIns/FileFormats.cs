using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileOptionsDialog(nint ParentWindowHandle, string Description, FileExtension Extension);

public sealed record FileFormat<TOptions>(string Description, IterableNE<FileExtension> Extensions, Func<FileRun<TOptions>, IO<Unit>> Run) where TOptions : class {
    public Option<HostView.Dialog> Options { get; init; }
    public Option<Func<FileOptionsDialog, IO<Unit>>> OptionsDialog { get; init; }
    public Func<TOptions, bool> Supports { get; init; } = static _ => true;

    internal bool HasOptions => Options.IsSome || OptionsDialog.IsSome;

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

file sealed class FileTypes<TOptions>(PlugInBody body, Seq<FileFormat<TOptions>> formats) where TOptions : class {
    internal PlugInBody PlugIn { get; } = body;

    internal bool HasDialogs { get; } = formats.Exists(static format => format.HasOptions);

    internal static FileTypes<TOptions> Bind<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<FileDefinition<TOptions>> {
        FileDefinition<TOptions> definition = TDefinition.Definition;
        Seq<FileFormat<TOptions>> formats = definition.Formats.ToSeq().Strict();
        Seq<HostView> views = definition.PlugIn.Views + formats.Choose(static format => format.Options.Map(static HostView (dialog) => dialog));
        return new(new PlugInBody(host, typeof(TDefinition).Assembly, definition.PlugIn with { Views = views }, members, registered), formats);
    }

    internal FileTypeList AddFileTypes(TOptions options)
        => PlugIn.Owner.Run(
            (from list in IO.lift(static () => new FileTypeList())
             from added in IO.lift(formats.Filter(format => format.Supports(options)).Traverse(format => {
                 string description = LocalText.Of(format.Description).Local;
                 int index = list.AddFileType(description, format.Extensions.Map(static extension => extension.To()), format.HasOptions);
                 return Conversions.Present(index).ToFin(Fault.Of(RhinoReason.Declined, description))
                     .Map(id => (Index: id, Format: format, Description: description));
             }).As())
             let dialogs = added.Filter(static row => row.Format.HasOptions).Bind(row => row.Format.Extensions.ToSeq().Map(extension =>
                 (Key: (row.Description, extension.Name.ToUpperInvariant()), Value: row.Format)))
             from unique in IO.lift(Conversions.Unique(dialogs, static row => row.Key))
             select list).OnMainThread,
            $"{nameof(FileTypeList)}.{nameof(FileTypeList.AddFileType)}")
            .IfFail(static _ => new FileTypeList());

    internal WriteFileResult Run(string filename, int index, RhinoDoc doc, TOptions options, Func<string, string> tableName)
        => PlugIn.Owner.Run(
            (from format in IO.lift(() => (index >= 0 ? formats.Filter(item => item.Supports(options)).Strict().At(index) : Option<FileFormat<TOptions>>.None)
                 .ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
             from path in IO.lift(FilePath.From(filename))
             from ran in format.Run(new FileRun<TOptions>(path, doc, options, tableName))
             select WriteFileResult.Success)
                | @catch(static error => error.IsCancellation, static _ => IO.pure(WriteFileResult.Cancel)),
            $"{nameof(FileFormat<>)}.{nameof(FileFormat<>.Run)}").IfFail(WriteFileResult.Failure);

    internal void DisplayOptionsDialog(nint parentWindowHandle, string description, string extension)
        => ignore(PlugIn.Owner.Run(
            (from attended in HostLifecycle.Interactive
             from wanted in IO.lift(extension.StartsWith('.') ? FileExtension.From(extension) : FileExtension.Named(extension))
             from format in IO.lift(Fin<FileFormat<TOptions>> () => formats.Filter(item => item.HasOptions
                     && string.Equals(LocalText.Of(item.Description).Local, description, StringComparison.Ordinal)
                     && toSeq(item.Extensions).Exists(ext => string.Equals(ext.Name, wanted.Name, StringComparison.OrdinalIgnoreCase))).Strict() switch {
                         [] => Fault.Of(RhinoReason.Missing, (description, extension)),
                         [var only] => only,
                         _ => Fault.Of(RhinoReason.Repeated, (description, extension)),
                     })
             from shown in format.OptionsDialog.Match(
                 Some: show => show(new FileOptionsDialog(parentWindowHandle, description, wanted)),
                 None: () => format.Options.Match(
                     Some: dialog => (parentWindowHandle == nint.Zero
                         ? Option<RhinoDoc>.None
                         : Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: false))
                             .Find(doc => RhinoEtoApp.MainWindowForDocument(doc) is { } window && window.NativeHandle == parentWindowHandle))
                         .Match(Some: dialog.Ask, None: () => new DocumentSource.Active().Use(dialog.Ask)),
                     None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, (description, extension)))))
             select unit).OnMainThread
                | @catch(static error => error.IsCancellation, static _ => unitIO),
            $"{nameof(HostView.Dialog)}.{nameof(HostView.Dialog.Ask)}"));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static (PlugInBody PlugIn, Func<FileReadOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile) Import<TDefinition>(
        FileImportPlugIn host, HostMembers members, Func<RhinoDoc, string, string> makeReferenceTableName, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileTypes<FileReadOptions> types = FileTypes<FileReadOptions>.Bind<TDefinition>(host, members, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, name => makeReferenceTableName(doc, name)) is WriteFileResult.Success);
    }

    public static (PlugInBody PlugIn, Func<FileWriteOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        bool ShouldDisplayOptionsDialog, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile) Export<TDefinition>(
        FileExportPlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileTypes<FileWriteOptions> types = FileTypes<FileWriteOptions>.Bind<TDefinition>(host, members, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog, types.HasDialogs,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, identity));
    }
}
