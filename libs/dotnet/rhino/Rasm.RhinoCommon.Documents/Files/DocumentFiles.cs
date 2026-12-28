using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ReadMode { Import, Insert, Reference, Open, New }

public sealed record DocumentFile(Option<FilePath> Path = default, WriteFormat Format = default, Option<ObjectTarget> Objects = default) {
    public bool UpdateDocumentPath { get; init; }

    public bool Dialogs { get; init; }

    internal bool Saves => UpdateDocumentPath || Path.IsNone;

    public static implicit operator DocumentFile(FilePath path) => new(path);
}

public sealed record FileTypeRow(Option<Guid> PlugIn, string Description, Seq<FileExtension> Extensions) {
    public bool Accepts(FilePath path) => Accepts(Extensions, path);

    public static Seq<FileTypeRow> Of(PlugInInfo info)
        => toSeq(info.FileTypeDescriptions)
            .Zip(toSeq(info.FileTypeExtensions), (description, patterns) => new FileTypeRow(
                Conversions.Present(info.Id),
                description,
                toSeq(patterns.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                    .Choose(static pattern => FileExtension.From(pattern.TrimStart('*')).ToOption())
                    .Strict()))
            .Strict();

    internal static Seq<FileExtension> Named(params Seq<string> extensions) => extensions.Choose(static extension => FileExtension.From(extension).ToOption()).Strict();

    internal static bool Accepts(Seq<FileExtension> extensions, FilePath path)
        => path.Extension.Exists(extension => extensions.Exists(accepted => string.Equals(accepted.To(), extension.To(), StringComparison.OrdinalIgnoreCase)));
}

public sealed record FileConversion(DocumentSource Source, params Seq<DocumentFile> Files) {
    public Func<RhinoDoc, IO<Unit>> Prepare { get; init; } = static _ => IO.pure(unit);
}

public sealed record ConversionProgress(int Index, int Count, FileConversion Item, Option<Fin<Seq<DocumentSave>>> Result = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentFiles {
    extension(FilePath path) {
        internal IO<FilePath> Existing => IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path).Map(_ => path));
    }

    extension(RhinoDoc doc) {
        public IO<Seq<Guid>> Read(
            FilePath path, ReadFormat format = default, ReadMode mode = ReadMode.Import, HostSetting scaleGeometry = HostSetting.Enabled, bool dialogs = false)
            => (from present in path.Existing
                from chosen in IO.lift((Conversions.Known(mode), Conversions.Known(scaleGeometry)).Apply(static (wanted, scale) => (Mode: wanted, Scale: scale)).As())
                from reading in IO.lift(format.For(path))
                let next = RhinoObject.NextRuntimeSerialNumber
                from read in (chosen.Mode, chosen.Scale, dialogs, reading) switch {
                    (ReadMode.Import, HostSetting.Enabled, false, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)),
                    (ReadMode.Import, HostSetting.Enabled, false, Func<ArchivableDictionary> options) => Calls.Accepted(() => doc.Import(path, options())),
                    (_, _, _, Func<ArchivableDictionary> dictionary) when RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                        => use(() => new FileReadOptions {
                            ImportMode = chosen.Mode is ReadMode.Import,
                            InsertMode = chosen.Mode is ReadMode.Insert,
                            ImportReferenceMode = chosen.Mode is ReadMode.Reference,
                            OpenMode = chosen.Mode is ReadMode.Open,
                            NewMode = chosen.Mode is ReadMode.New,
                            BatchMode = !dialogs,
                            UseScaleGeometry = chosen.Scale is not HostSetting.Kept,
                            ScaleGeometry = chosen.Scale is HostSetting.Enabled,
                            AllowUserInterfaceWithHeadlessDocument = dialogs,
                        })
                            .Bind(options => Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                                >> Calls.Accepted(() => RhinoDoc.ReadFile(path, options)))
                            .Bracket(),
                    (_, _, _, Func<ArchivableDictionary> or Func<RhinoDoc, FilePath, Fin<Unit>> or null)
                        => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (doc.RuntimeSerialNumber, chosen, dialogs, format))),
                }
                select Conversions.Rows(doc.Objects.AllObjectsSince(next > 0u ? next - 1u : 0u)).Map(static found => found.Id).Strict()).OnMainThread;

        public IO<Seq<DocumentSave>> Write(params Seq<DocumentFile> files)
            => (from rows in files.MapM(file => Planned(doc, file))
                from distinct in IO.lift(Conversions.Unique(rows, static row => row.Path))
                from stages in rows.Filter(static row => row.Staged).Map(static row => row.Path.Folder).Distinct().MapM(Stage)
                let staging = toHashMap(stages)
                from written in toSeq(rows.OrderByDescending(static row => row.Staged)).MapM(row =>
                    Delivered(doc, row.Path, row.File, row.Writing, staging.Find(row.Path.Folder).Filter(_ => row.Staged)))
                from published in unless(stages.IsEmpty, Published(stages)).As()
                let saves = toHashMap(written)
                select rows.Choose(row => saves.Find(row.Path)).Strict()).Bracket().OnMainThread;
    }

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction)
                && (info.IsLoaded || (info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent))))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

    // --- [WRITES]

    private static IO<(DocumentFile File, FilePath Path, Writing Writing, bool Staged)> Planned(RhinoDoc doc, DocumentFile file)
        => from own in IO.lift(() => Conversions.Present(doc.Path).Bind(static held => FilePath.From(held).ToOption()))
           from path in IO.lift((file.Path || own).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)))
           let model = FileTypeRow.Accepts([ModelFormat.Extension], path)
           let lowered = file.Format.Lowered
           from known in (lowered.Extensions.IsEmpty, model) switch {
               (true, true) => unitIO,
               (true, false) => FileTypes(PlugInType.FileExport)
                   .Bind(types => IO.lift(Fault.Unless(types.Exists(type => type.Accepts(path)), RhinoReason.Unsupported, path))),
               (false, _) => IO.lift(Fault.Unless(FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, file.Format))),
           }
           from supported in IO.lift(Fault.Unless(lowered.Writing switch {
               null or ModelFormat => !file.Saves || (file.Objects.IsNone && (model || file.Path.IsNone)),
               Func<ArchivableDictionary> => !file.Saves,
               Func<RhinoDoc, FilePath, Fin<Unit>> => !file.Saves && !file.Dialogs,
           }, RhinoReason.Unsupported, file))
           from writable in when(doc.IsReadOnly,
               from source in own.Traverse(static held => FilePublication.Identity(held, follow: true)).As()
               from target in FilePublication.Identity(path, follow: true)
               from other in IO.lift(Fault.Unless(target.IsNone || source.Flatten() != target, RhinoReason.Unwritable, path))
               select unit).As()
           select (file, path, lowered.Writing, Staged: !model && !file.Saves);

    private static IO<(FolderPath Folder, DirectoryInfo Stage)> Stage(FolderPath folder)
        => Scopes.Acquired(
                IO.lift(() => Directory.CreateDirectory(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), ".tmp")))),
                static held => IO.lift(() => held.Delete(recursive: true)))
            .Map(held => (folder, held));

    private static IO<(FilePath Path, DocumentSave Save)> Delivered(RhinoDoc doc, FilePath path, DocumentFile file, Writing writing, Option<DirectoryInfo> stage)
        => from staged in IO.lift(stage.Traverse(held => FilePath.From(Path.Join(held.FullName, Path.GetFileName(path.To())))).As())
           let target = staged.IfNone(path)
           from save in Written(doc, target, file, writing)
           from present in IO.lift(() => Fault.Unless(File.Exists(target), RhinoReason.Unwritable, path))
           select (path, save with { Document = doc.RuntimeSerialNumber, Path = path, Selected = file.Objects.IsSome });

    private static IO<Unit> Published(Seq<(FolderPath Folder, DirectoryInfo Stage)> stages)
        => from files in IO.lift(() => stages.Bind(static row => toSeq(row.Stage.EnumerateFiles("*", SearchOption.AllDirectories))
                   .Map(file => (Staged: file.FullName, Target: Path.Join(row.Folder.To(), Path.GetRelativePath(row.Stage.FullName, file.FullName)))))
               .Traverse(static file => (FilePath.From(file.Staged), FilePath.From(file.Target)).Apply(static (staged, target) => (Staged: staged, Target: target)).As()).As())
           from folders in IO.lift(() => files.Map(static file => file.Target.Folder).Distinct().Iter(static folder => ignore(Directory.CreateDirectory(folder))))
           from published in FilePublication.Together(files, FileWriteMode.Overwrite)
           select published;

    private static IO<DocumentSave> Written(RhinoDoc doc, FilePath path, DocumentFile file, Writing writing)
        => file.Objects.Match(
            None: () => Sent(doc, path, file, writing),
            Some: objects => (objects, writing) switch {
                (ObjectTarget.Definition definition, null) => ExportDefinition(doc, definition.Id, path).Map(_ => Saved(doc, path, file)),
                (ObjectTarget.Definition definition, _) => ThroughArchive(path, staging => ExportDefinition(doc, definition.Id, staging),
                    copy => Sent(copy, path, file with { Objects = None }, writing)),
                (_, Func<RhinoDoc, FilePath, Fin<Unit>>) => objects.In(doc).Bind(found => ExportWithWriter(doc, path, file, writing, found)),
                (_, ModelFormat or Func<ArchivableDictionary> or null) => objects.In(doc).Bind(found => WithSelection(doc, found, Sent(doc, path, file, writing))),
            });

    private static IO<DocumentSave> Sent(RhinoDoc doc, FilePath path, DocumentFile file, Writing writing)
        => writing switch {
            Func<RhinoDoc, FilePath, Fin<Unit>> direct => IO.lift(() => direct(doc, path)).Map(_ => Saved(doc, path, file)),
            ModelFormat or Func<ArchivableDictionary> or null => (
                from options in use(() => new FileWriteOptions {
                    SuppressDialogBoxes = !file.Dialogs,
                    AllowUserInterfaceWithHeadlessDocument = file.Dialogs,
                    UpdateDocumentPath = file.Saves,
                    WriteSelectedObjectsOnly = file.Objects.IsSome,
                })
                from flags in writing switch {
                    ModelFormat format => IO.lift(() => format.Apply(options, Native.Available)),
                    Func<ArchivableDictionary> dictionary => Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                        .Map(static _ => default((rhino_write_flags Stated, rhino_write_flags Values))),
                    null or Func<RhinoDoc, FilePath, Fin<Unit>> => IO.pure(default((rhino_write_flags Stated, rhino_write_flags Values))),
                }
                from written in Native.Available
                    ? DocumentSave.Written(doc, path, options, flags)
                    : IO.lift(() => Fault.Unless(doc.WriteFile(path, options), RhinoReason.Unwritable, path).Map(_ => Saved(doc, path, file)))
                select written).Bracket(),
        };

    private static DocumentSave Saved(RhinoDoc doc, FilePath path, DocumentFile file)
        => new(doc.RuntimeSerialNumber, path) {
            Destination = Some(file.Saves ? SaveDestination.Document : SaveDestination.Export),
            State = Some(WriteState.Succeeded),
            Batch = !file.Dialogs,
        };

    private static IO<Unit> ExportDefinition(RhinoDoc doc, Guid id, FilePath path)
        => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id))
            .Bind(definition => Calls.Accepted(() => doc.InstanceDefinitions.Export(definition.Index, path)));

    private static IO<DocumentSave> ExportWithWriter(RhinoDoc doc, FilePath path, DocumentFile file, Writing writing, Seq<RhinoObject> objects) {
        bool subset = !objects.IsEmpty && objects.ForAll(static item => !item.IsHidden && !item.IsLocked && !item.IsReference);
        HashSet<Guid> ids = toHashSet(objects.Map(static item => item.Id));
        return ThroughArchive(path,
            staging => subset ? WithSelection(doc, objects, Archive(doc, staging, selected: true)) : Archive(doc, staging, selected: false),
            copy => (subset ? unitIO : ObjectTarget.All.Every(ObjectType.AnyObject).In(copy).Bind(found =>
                IO.lift(() => Calls.Each(found.Filter(item => !item.IsInstanceDefinitionGeometry && !ids.Contains(item.Id)),
                    (item, index) => Fault.Unless(copy.Objects.Delete(item, quiet: true, ignoreModes: true), RhinoReason.Declined, item.Id, index))).Map(unit)))
                >> Sent(copy, path, file with { Objects = None }, writing));
    }

    private static IO<T> WithSelection<T>(RhinoDoc doc, Seq<RhinoObject> objects, IO<T> write)
        => Scopes.Acquired(Selection.Read(doc), before => before.Select(doc, SelectionChange.Replaced))
            .Bind(_ => Selection.OfObjects(objects.Map(static item => item.Id), ObjectSelection.Selected).Select(doc, SelectionChange.Replaced) >> write)
            .Bracket();

    private static IO<T> ThroughArchive<T>(FilePath path, Func<FilePath, IO<Unit>> stage, Func<RhinoDoc, IO<T>> write)
        => (from folder in Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()), static held => IO.lift(() => held.Delete(recursive: true)))
            from staged in IO.lift(FilePath.From(Path.Combine(folder.FullName, Path.ChangeExtension(Path.GetFileName(path.To()), ModelFormat.Extension.To()))))
            from created in stage(staged)
            from written in new DocumentSource.Read(staged).Use(write)
            select written).Bracket();

    private static IO<Unit> Archive(RhinoDoc doc, FilePath path, bool selected)
        => use(() => new FileWriteOptions {
            SuppressDialogBoxes = true,
            UpdateDocumentPath = false,
            WriteSelectedObjectsOnly = selected,
        }).Bind(options => Calls.Accepted(() => doc.Write3dmFile(path, options))).Bracket();

    public static IO<Seq<Fin<Seq<DocumentSave>>>> Convert(Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>> report, bool continueOnFailure = true)
        => items.FoldWhileM(
            Seq<Fin<Seq<DocumentSave>>>(),
            (done, item) =>
                from unattended in IO.lift(static () => RhinoApp.IsRunningUnattended)
                from turned in unless(unattended, MainLoop.Turn).As()
                let progress = new ConversionProgress(done.Count, items.Count, item)
                from started in report(progress)
                from result in item.Source.Use(IO<Seq<DocumentSave>> (RhinoDoc doc) => item.Prepare(doc).Bind(_ => doc.Write(item.Files)))
                    .Map(static written => Fin.Succ(written))
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<DocumentSave>>(error)))
                from finished in report(progress with { Result = Some(result) })
                select done.Add(result),
            step => continueOnFailure || step.State.Last.ForAll(static result => result.IsSucc))
            .As()
            .OnMainThread;
}
