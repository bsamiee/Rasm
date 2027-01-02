using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ReadMode { Import, Insert, Reference, Open, New }

public sealed record FileImport(FilePath Path, ReadFormat Format = default) {
    public ReadMode Mode { get; init; }
    public HostSetting ScaleGeometry { get; init; } = HostSetting.Enabled;
    public bool Dialogs { get; init; }
    public Option<bool> AllowUserInterfaceWithHeadlessDocument { get; init; }
    public bool AllowDamage { get; init; }

    public static implicit operator FileImport(FilePath path) => new(path);
}

public sealed record DocumentFile(Option<FilePath> Path = default, WriteFormat Format = default, Option<ObjectTarget> Objects = default) {
    public bool UpdateDocumentPath { get; init; }
    public bool Dialogs { get; init; }
    public Option<bool> AllowUserInterfaceWithHeadlessDocument { get; init; }

    internal bool Saves => UpdateDocumentPath || Path.IsNone;

    public static implicit operator DocumentFile(FilePath path) => new(Path: path);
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
    public FileWriteMode Mode { get; init; } = FileWriteMode.Overwrite;
    public Func<RhinoDoc, IO<Unit>> Prepare { get; init; } = static _ => IO.pure(unit);
}

public sealed record ConversionProgress(int Index, int Count, FileConversion Item, Option<Fin<Seq<DocumentSave>>> Result = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentFiles {
    private sealed record PlannedFile(DocumentFile File, FilePath Path, Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Write, bool Model, bool Staged);

    extension(FilePath path) {
        internal IO<FilePath> Existing => IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path).Map(_ => path));

        internal IO<FilePath> Readable(bool allowDamage)
            => (from present in path.Existing
                let model = ModelFormat.Accepts(path)
                from current in IO.lift(() => Fault.Unless(!model || !Archives.IsNewer(path), RhinoReason.Newer, path))
                from whole in when(model && !allowDamage, Archives.Use(path, static _ => unitIO, Some((File3dm.TableTypeFilter.Properties, File3dm.ObjectTypeFilter.None)))).As()
                select path).OffMainThread;
    }

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction)
                && (info.IsLoaded || (info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent))))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

    // --- [DOCUMENTS]

    extension(RhinoDoc doc) {
        public Option<FilePath> SavedFile => Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());

        public IO<Seq<Guid>> Read(FileImport file)
            => file.Path.Readable(file.AllowDamage).Bind(_ => (
                from chosen in IO.lift((Conversions.Known(file.Mode), Conversions.Known(file.ScaleGeometry)).Apply(static (mode, scale) => (Mode: mode, Scale: scale)).As())
                from reading in IO.lift(file.Format.For(file.Path))
                let next = RhinoObject.NextRuntimeSerialNumber
                from read in reading switch {
                    Func<RhinoDoc, FilePath, Fin<Unit>> direct when chosen is (ReadMode.Import, HostSetting.Enabled) && !file.Dialogs && !file.AllowUserInterfaceWithHeadlessDocument.Exists(identity)
                        => IO.lift(() => direct(doc, file.Path)),
                    Func<ArchivableDictionary> dictionary => IO.lift(() => ReadInto(doc, file, chosen, dictionary)),
                    Func<RhinoDoc, FilePath, Fin<Unit>> or null => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, file)),
                }
                select Conversions.Rows(doc.Objects.AllObjectsSince(next > 0u ? next - 1u : 0u)).Map(static found => found.Id).Strict()).OnMainThread);

        public IO<Seq<DocumentSave>> Write(Seq<DocumentFile> files, FileWriteMode mode = FileWriteMode.Overwrite)
            => from rows in files.MapM(file => Planned(doc, file, mode))
               from distinct in IO.lift(Conversions.Unique(rows, static row => row.Path))
               from refreshed in unless(rows.IsEmpty, FieldText.Refresh(doc)).As()
               from saves in atomIO(HashMap<FilePath, DocumentSave>())
               from written in Copied(doc, rows.Choose(static row => row.File.Objects).Distinct().Strict(), HashMap<ObjectTarget, RhinoDoc>(), copies => {
                   return FilePublication.Together(
                       rows.Filter(static row => row.Staged).Map<(FilePath Target, BlobSource Source)>(row => (row.Path, new BlobSource.PathWriter(path => Kept(row, path)) {
                           Output = row.Model ? PathOutput.RelativeToFolder : PathOutput.WithSiblings,
                       })).Strict(),
                       mode,
                       ready: rows.Filter(static row => !row.Staged).IterM(row => Kept(row, row.Path)));

                   IO<Unit> Kept(PlannedFile row, FilePath path)
                       => row.Write(row.File.Objects.Bind(target => copies.Find(target)).IfNone(doc), path, row.File).OnMainThread
                           .Bind(save => saves.SwapIO(held => held.Add(row.Path, save with {
                               Document = doc.RuntimeSerialNumber,
                               Path = row.Path,
                               Selected = row.File.Objects.IsSome,
                           })))
                           .Map(static _ => unit);
               })
               from held in saves.ValueIO
               select rows.Choose(row => held.Find(row.Path)).Strict();
    }

    private static Fin<Unit> ReadInto(RhinoDoc doc, FileImport file, (ReadMode Mode, HostSetting Scale) chosen, Func<ArchivableDictionary> dictionary) {
        using FileReadOptions options = new() {
            ImportMode = chosen.Mode is ReadMode.Import or ReadMode.Insert or ReadMode.Reference,
            InsertMode = chosen.Mode is ReadMode.Insert,
            ImportReferenceMode = chosen.Mode is ReadMode.Reference,
            OpenMode = chosen.Mode is ReadMode.Open,
            NewMode = chosen.Mode is ReadMode.New,
            BatchMode = !file.Dialogs,
            UseScaleGeometry = chosen.Scale is not HostSetting.Kept,
            ScaleGeometry = chosen.Scale is HostSetting.Enabled,
            AllowUserInterfaceWithHeadlessDocument = file.AllowUserInterfaceWithHeadlessDocument.IfNone(file.Dialogs),
        };
        return Fault.Unless(options.OptionsDictionary.ReplaceContentsWith(dictionary()), RhinoReason.Declined, file.Format)
            .Bind(_ => Fault.Unless(UnsafeNativeMethods.RHC_RhinoReadFile(doc.RuntimeSerialNumber, file.Path, Interop.FileReadOptionsConstPointer(options)),
                RhinoReason.Unreadable, file.Path));
    }

    // --- [WRITES]

    private static IO<PlannedFile> Planned(RhinoDoc doc, DocumentFile file, FileWriteMode mode)
        => from held in IO.lift(() => (Path: doc.SavedFile, ReadOnly: doc.IsReadOnly)).OnMainThread
           from path in IO.lift((file.Path || held.Path).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)))
           let model = ModelFormat.Accepts(path)
           let lowered = file.Format.Lowered
           from known in (lowered.Extensions.IsEmpty, model) switch {
               (true, true) => unitIO,
               (true, false) => FileTypes(PlugInType.FileExport)
                   .Bind(types => IO.lift(Fault.Unless(types.Exists(type => type.Accepts(path)), RhinoReason.Unsupported, path))),
               (false, _) => IO.lift(Fault.Unless(FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, file.Format))),
           }
           from supported in IO.lift((
                   Fault.Unless(!file.Saves || (file.Objects.IsNone && (model || file.Path.IsNone) && file.Format is null or ModelFormat), RhinoReason.Unsupported, file),
                   Fault.Unless(file.Objects.IsNone || file.Format is not (FilePdf or ModelFormat { SelectedSubobjects: HostSetting.Enabled }), RhinoReason.Unsupported, file))
               .Apply(static (_, _) => unit).As())
           from source in held.Path.Traverse(static own => FilePublication.Identity(own, follow: true)).As()
           from target in FilePublication.Identity(path, follow: true)
           let same = target.IsSome && source.Flatten() == target
           from writable in IO.lift(Fault.Unless(!held.ReadOnly || !same, RhinoReason.Unwritable, path))
           from unlocked in IO.lift(Fin<Unit> () => model && target.IsSome && !same && Seq(".rhl", "rhl").Exists(mark => File.Exists(path.To() + mark))
               ? Fault.Of(RhinoReason.Taken, path, inner: Error.New(Worksession.GetLockInformation(path)))
               : unit)
           let staged = !file.Saves && !same && file.Format is not ModelFormat { Backups.IsSome: true }
           from free in IO.lift(Fault.Unless(staged || target.IsNone || file.Path.IsNone || mode is FileWriteMode.Overwrite, RhinoReason.Taken, path))
           select new PlannedFile(file, path, lowered.Write, model, staged);

    public static IO<Seq<Fin<Seq<DocumentSave>>>> Convert(
        Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>>? report = null, bool continueOnFailure = true, Option<HostEvent<Unit>> stop = default) {
        return (from stopped in atomIO(value: false)
                from heard in stop.Traverse(signal => signal.Within(_ => stopped.SwapIO(static _ => true).Map(static _ => unit))).As()
                from run in items.FoldWhileM(
                    (Done: Seq<Fin<Seq<DocumentSave>>>(), Paths: HashSet<EqStringOrdinalIgnoreCase, string>()),
                    (held, item) => stopped.Value ? IO.pure(Advance(held, more: false)) : Converted(held.Done.Count, held.Paths, item).Map(result => Advance((
                        Done: held.Done.Add(result),
                        Paths: result.Fold(held.Paths, static (paths, saves) => paths.TryAddRange(saves.Choose(static save => save.Path).Map(static path => path.To())))),
                        continueOnFailure || result.IsSucc)))
                select run.Done).Bracket().OnMainThread;

        static Next<T, T> Advance<T>(T state, bool more) => more ? Loop(state) : Pure(state);

        IO<Fin<Seq<DocumentSave>>> Converted(int index, HashSet<EqStringOrdinalIgnoreCase, string> paths, FileConversion item) {
            ConversionProgress progress = new(index, items.Count, item);
            return from caller in IO.env
                   from started in Told(progress)
                   from result in (IO.lift(Unwritten(item.Files.Choose(static file => file.Path))) >> item.Source.Use(IO<Fin<Seq<DocumentSave>>> (RhinoDoc doc) =>
                           (item.Prepare(doc) >> IO.lift(() => Unwritten(item.Files.Choose(file => file.Path.IsNone ? doc.SavedFile : None)))).OnMainThread
                           .Bind(_ => doc.Write(item.Files, item.Mode).Map(static written => Fin.Succ(written))
                               | @catch(error => error.Is(Errors.Cancelled) && !caller.Token.IsCancellationRequested,
                                   error => IO.pure(Fin.Fail<Seq<DocumentSave>>(Fault.Of(RhinoReason.Declined, item.Source, inner: error)))))))
                       | @catch(RhinoResults.NotCancelled, static error => IO.pure(Fin.Fail<Seq<DocumentSave>>(error)))
                   from finished in Told(progress with { Result = Some(result) })
                   from unattended in IO.lift(static () => RhinoApp.IsRunningUnattended)
                   from turned in unless(unattended, MainLoop.Turn).As() | @catch(static error => error.Only(RhinoReason.Unavailable), static _ => unitIO)
                   select result;

            Fin<Unit> Unwritten(Seq<FilePath> targets)
                => targets.Find(path => paths.Contains(path.To())).Match<Fin<Unit>>(Some: static path => Fault.Of(RhinoReason.Repeated, path), None: static () => unit);
        }

        IO<Unit> Told(ConversionProgress progress) => (report?.Invoke(progress) ?? unitIO).OnMainThread;
    }

    // --- [COPIES]

    private static IO<T> Copied<T>(RhinoDoc doc, Seq<ObjectTarget> targets, HashMap<ObjectTarget, RhinoDoc> copies, Func<HashMap<ObjectTarget, RhinoDoc>, IO<T>> body)
        => targets.Head.Match(
            Some: target => Copied(doc, target, copy => Copied(doc, targets.Tail, copies.Add(target, copy), body)),
            None: () => body(copies));

    private static IO<T> Copied<T>(RhinoDoc doc, ObjectTarget target, Func<RhinoDoc, IO<T>> body) {
        return IO.lift(() => Conversions.Present(doc.Name)).OnMainThread.Bind(title => target is ObjectTarget.Definition definition
            ? Copy(path => Definitions.Export(doc, definition.Id, path), title, body)
            : from chosen in target.In(doc).Map(static found => (
                  Ids: found.Map(static item => item.Id).Distinct().Strict(),
                  Selectable: found.ForAll(static item => item.IsSelectable(ignoreSelectionState: true, ignoreGripsState: true, ignoreLayerLocking: false, ignoreLayerVisibility: false)),
                  References: found.Exists(static item => item.IsReference))).OnMainThread
              from present in IO.lift(Fault.Unless(!chosen.Ids.IsEmpty, RhinoReason.Missing, target))
              from value in Copy(path => chosen.Selectable
                  ? Selected(doc, chosen.Ids, path, chosen.References)
                  : Copy(whole => Archive(doc, whole, selected: false, chosen.References), None,
                      copy => Shown(copy, chosen.Ids) >> Selected(copy, chosen.Ids, path, references: false)),
                  title, copy => Shown(copy, chosen.Ids) >> body(copy))
              select value);

        static IO<TResult> Copy<TResult>(Func<FilePath, IO<Unit>> write, Option<string> name, Func<RhinoDoc, IO<TResult>> read)
            => new BlobSource.PathWriter(write, ModelFormat.Extension).Use(path => new DocumentSource.Read(path) { AllowDamage = true }.Use(read), name);
    }

    private static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids, FilePath path, bool references)
        => SelectionSet.Read(doc).Bind(before => {
            IO<Unit> write = Archive(doc, path, selected: true, references);
            return before.SubObjects.IsEmpty && before.Grips.IsEmpty && toHashSet(before.Objects.Map(static row => row.Id)) == toHashSet(ids)
                ? write
                : (SelectionSet.OfObjects(ids, ObjectSelection.Selected).Select(doc, SelectionChange.Replace) >> write)
                    .Ensuring(before.Select(doc, SelectionChange.Replace));
        }).OnMainThread;

    private static IO<Unit> Archive(RhinoDoc doc, FilePath path, bool selected, bool references)
        => IO.lift(() => ModelFormat.Default with { PreviewImage = false, IncludeReferenceModels = references && Native.Available ? HostSetting.Enabled : HostSetting.Kept })
            .Bind(format => DocumentSave.Written(doc, path, new DocumentFile(path, format), options => {
                options.WriteSelectedObjectsOnly = selected;
                return format.Apply(options);
            })).Map(static _ => unit).OnMainThread;

    private static IO<Unit> Shown(RhinoDoc copy, Seq<Guid> ids)
        => IO.lift(() => Calls.Each(ids, (id, index) =>
            from found in Conversions.Required(copy.Objects.FindId(id), index, id)
            let layer = found.Attributes.LayerIndex
            from visible in Fault.Unless(copy.Layers[layer].IsVisible || copy.Layers.ForceLayerVisible(layer), RhinoReason.Declined, id, index)
            from normal in Fault.Unless(found.Attributes.Mode switch {
                ObjectMode.Hidden => copy.Objects.Show(id, ignoreLayerMode: true),
                ObjectMode.Locked => copy.Objects.Unlock(id, ignoreLayerMode: true),
                _ => true,
            }, RhinoReason.Declined, id, index)
            select unit)).Map(static _ => unit).OnMainThread;
}
