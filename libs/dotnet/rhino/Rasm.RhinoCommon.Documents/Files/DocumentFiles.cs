using System.ComponentModel;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ReadMode { Import, Insert, Reference, Open, New }

public sealed record FileImport(FilePath Path, ReadFormat Format = default) {
    public ReadMode Mode { get; init; }

    public HostSetting ScaleGeometry { get; init; } = HostSetting.Enabled;

    public bool Dialogs { get; init; }

    [Description("Reads what is left of a damaged 3dm file, which is refused otherwise")]
    public bool AllowDamage { get; init; }

    public static implicit operator FileImport(FilePath path) => new(path);
}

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
    public FileWriteMode Mode { get; init; } = FileWriteMode.Overwrite;

    public Func<RhinoDoc, IO<Unit>> Prepare { get; init; } = static _ => IO.pure(unit);
}

public sealed record ConversionProgress(int Index, int Count, FileConversion Item, Option<Fin<Seq<DocumentSave>>> Result = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentFiles {
    private sealed record PlannedFile(DocumentFile File, FilePath Path, Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Write, bool Model, bool Staged);

    extension(FilePath path) {
        internal IO<FilePath> Existing => IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path).Map(_ => path));

        [Description("Answers why Rhino cannot read a file before it is asked to. Rhino refuses a newer one with a message a person has to close, and opens what is left of a damaged one as if it were whole")]
        internal IO<FilePath> Readable(bool allowDamage)
            => (from present in path.Existing
                let model = ModelFormat.Accepts(path)
                from current in IO.lift(() => Fault.Unless(!model || !Archives.IsNewer(path), RhinoReason.Newer, path))
                from whole in when(model && !allowDamage, Archives.Use(path, static _ => unitIO, Some((File3dm.TableTypeFilter.Properties, File3dm.ObjectTypeFilter.None)))).As()
                select path).OffMainThread;
    }

    extension(RhinoDoc doc) {
        [Description("File the document was opened from or last saved to")]
        public Option<FilePath> SavedFile => Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());

        public IO<Seq<Guid>> Read(FileImport file)
            => file.Path.Readable(file.AllowDamage).Bind(_ => (
                from chosen in IO.lift((Conversions.Known(file.Mode), Conversions.Known(file.ScaleGeometry)).Apply(static (mode, scale) => (Mode: mode, Scale: scale)).As())
                from reading in IO.lift(file.Format.For(file.Path))
                let next = RhinoObject.NextRuntimeSerialNumber
                from read in (chosen.Mode, chosen.Scale, file.Dialogs, reading) switch {
                    (ReadMode.Import, HostSetting.Enabled, false, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, file.Path)),
                    (ReadMode.Import, HostSetting.Enabled, false, Func<ArchivableDictionary> options) => Calls.Accepted(() => doc.Import(file.Path, options())),
                    (_, _, _, Func<ArchivableDictionary> dictionary) when RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                        => use(() => new FileReadOptions {
                            ImportMode = chosen.Mode is ReadMode.Import,
                            InsertMode = chosen.Mode is ReadMode.Insert,
                            ImportReferenceMode = chosen.Mode is ReadMode.Reference,
                            OpenMode = chosen.Mode is ReadMode.Open,
                            NewMode = chosen.Mode is ReadMode.New,
                            BatchMode = !file.Dialogs,
                            UseScaleGeometry = chosen.Scale is not HostSetting.Kept,
                            ScaleGeometry = chosen.Scale is HostSetting.Enabled,
                            AllowUserInterfaceWithHeadlessDocument = file.Dialogs,
                        })
                            .Bind(options => Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                                >> Calls.Accepted(() => RhinoDoc.ReadFile(file.Path, options)))
                            .Bracket(),
                    (_, _, _, Func<ArchivableDictionary> or Func<RhinoDoc, FilePath, Fin<Unit>> or null)
                        => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (doc.RuntimeSerialNumber, file))),
                }
                select Conversions.Rows(doc.Objects.AllObjectsSince(next > 0u ? next - 1u : 0u)).Map(static found => found.Id).Strict()).OnMainThread);

        public IO<Seq<DocumentSave>> Write(Seq<DocumentFile> files, FileWriteMode mode = FileWriteMode.Overwrite)
            => from rows in files.MapM(file => Planned(doc, file, mode))
               from distinct in IO.lift(Conversions.Unique(rows, static row => row.Path))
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

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction)
                && (info.IsLoaded || (info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent))))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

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

    [Description("""
        Converts one model after another. Each arrives with all of its files or none, and a person at Rhino gets a turn between two.
        `stop` ends the run after the model at hand and answers with every model done. A cancellation takes the model at hand back and fails.
        A model whose writer is cancelled in Rhino fails alone, and so does one that would replace a file an earlier model of the run wrote
        """)]
    public static IO<Seq<Fin<Seq<DocumentSave>>>> Convert(
        Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>>? report = null, bool continueOnFailure = true, Option<HostEvent<Unit>> stop = default) {
        return (from stopped in atomIO(value: false)
                from heard in stop.Traverse(signal => signal.Within(_ => stopped.SwapIO(static _ => true).Map(static _ => unit))).As()
                from run in items.FoldM((Done: Seq<Fin<Seq<DocumentSave>>>(), Open: true), (held, item) => held.Open ? Converted(stopped, held.Done, item) : IO.pure(held))
                select run.Done).Bracket().OnMainThread;

        IO<(Seq<Fin<Seq<DocumentSave>>> Done, bool Open)> Converted(Atom<bool> stopped, Seq<Fin<Seq<DocumentSave>>> done, FileConversion item) {
            ConversionProgress progress = new(done.Count, items.Count, item);
            return from caller in IO.env
                   from started in Told(progress)
                   from result in (IO.lift(Unwritten(done, item)) >> item.Source.Use(IO<Seq<DocumentSave>> (RhinoDoc doc) => item.Prepare(doc).OnMainThread
                           .Bind(_ => doc.Write(item.Files, item.Mode) | @catch(error => error.Is(Errors.Cancelled) && !caller.Token.IsCancellationRequested,
                               error => IO.fail<Seq<DocumentSave>>(Fault.Of(RhinoReason.Declined, item.Source, inner: error))))))
                       .Map(static written => Fin.Succ(written))
                       | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<DocumentSave>>(error)))
                   from finished in Told(progress with { Result = Some(result) })
                   from unattended in IO.lift(static () => RhinoApp.IsRunningUnattended)
                   from turned in unless(unattended, MainLoop.Turn).As() | @catch(static error => error.Only(RhinoReason.Unavailable), static _ => unitIO)
                   select (Done: done.Add(result), Open: (continueOnFailure || result.IsSucc) && !stopped.Value);
        }

        IO<Unit> Told(ConversionProgress progress) => (report?.Invoke(progress) ?? unitIO).OnMainThread;

        static Fin<Unit> Unwritten(Seq<Fin<Seq<DocumentSave>>> done, FileConversion item)
            => item.Files.Choose(static file => file.Path).Find(path => done.Exists(result => result.ToOption().Exists(saves => saves.Exists(save =>
                    save.Path.Exists(earlier => string.Equals(earlier.To(), path.To(), StringComparison.OrdinalIgnoreCase))))))
                .Match<Fin<Unit>>(Some: static path => Fault.Of(RhinoReason.Repeated, path), None: static () => unit);
    }

    // --- [COPIES]

    private static IO<T> Copied<T>(RhinoDoc doc, Seq<ObjectTarget> targets, HashMap<ObjectTarget, RhinoDoc> copies, Func<HashMap<ObjectTarget, RhinoDoc>, IO<T>> body)
        => targets.Head.Match(
            Some: target => Copied(doc, target, copy => Copied(doc, targets.Tail, copies.Add(target, copy), body)),
            None: () => body(copies));

    private static IO<T> Copied<T>(RhinoDoc doc, ObjectTarget target, Func<RhinoDoc, IO<T>> body)
        => (from folder in Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()), static held => IO.lift(() => held.Delete(recursive: true)))
            from title in IO.lift(() => Conversions.Present(Path.GetFileNameWithoutExtension(doc.Name)).IfNone(nameof(RhinoDoc))).OnMainThread
            from paths in IO.lift((FilePath.From(Path.Join(folder.FullName, title + ModelFormat.Extension.To())),
                    FilePath.From(Path.Join(folder.FullName, folder.Name + ModelFormat.Extension.To())))
                .Apply(static (chosen, whole) => (Chosen: chosen, Whole: whole)).As())
            from ids in target is ObjectTarget.Definition definition
                ? Definitions.Export(doc, definition.Id, paths.Chosen).Map(static _ => Seq<Guid>())
                : Archived(doc, target, paths.Chosen, paths.Whole)
            from value in new DocumentSource.Read(paths.Chosen) { AllowDamage = true }.Use(copy => Shown(copy, ids) >> body(copy))
            select value).Bracket();

    private static IO<Seq<Guid>> Archived(RhinoDoc doc, ObjectTarget target, FilePath path, FilePath whole)
        => from chosen in target.In(doc).Bind(static found => IO.lift(() => (
               Ids: found.Map(static item => item.Id).Distinct().Strict(),
               Selectable: found.ForAll(static item => item.IsSelectable(ignoreSelectionState: true, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true)),
               References: found.Exists(static item => item.IsReference)))).OnMainThread
           from present in IO.lift(Fault.Unless(!chosen.Ids.IsEmpty, RhinoReason.Missing, target))
           from archived in chosen.Selectable
               ? Selected(doc, chosen.Ids, path, chosen.References)
               : Archive(doc, whole, selected: false, chosen.References)
                   >> new DocumentSource.Read(whole) { AllowDamage = true }.Use(copy => Shown(copy, chosen.Ids) >> Selected(copy, chosen.Ids, path, references: false))
           select chosen.Ids;

    private static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids, FilePath path, bool references)
        => (from before in SelectionSet.Read(doc)
            let held = before.SubObjects.IsEmpty && before.Grips.IsEmpty && toHashSet(before.Objects.Map(static row => row.Id)) == toHashSet(ids)
            from chosen in unless(held, Scopes.Released(before.Select(doc, SelectionChange.Replace))
                >> SelectionSet.OfObjects(ids, ObjectSelection.Selected).Select(doc, SelectionChange.Replace)).As()
            from written in Archive(doc, path, selected: true, references)
            select written).Bracket().OnMainThread;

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
