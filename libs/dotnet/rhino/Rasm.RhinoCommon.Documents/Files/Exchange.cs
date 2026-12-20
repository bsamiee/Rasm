using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ReadMode { Import, Insert, Reference, Open, New }

// --- [MODELS] --------------------------------------------------------------------------

public closed record WriteTarget {
    public sealed record Copy(FilePath Path) : WriteTarget;

    public sealed record SaveAs(FilePath Path) : WriteTarget;

    public sealed record Save : WriteTarget;

    public sealed record Template(FilePath Path) : WriteTarget;

    public static implicit operator WriteTarget(FilePath path) => new Copy(path);

    internal Fin<FilePath> Located(RhinoDoc doc)
        => this switch {
            Copy copy => copy.Path,
            SaveAs save => save.Path,
            Template template => template.Path,
            Save => Conversions.Present(doc.Path).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)).Bind(static path => FilePath.From(path)),
        };

    internal bool Accepts(Writing writing, FilePath path, Option<ObjectTarget> scope)
        => (this, writing) switch {
            (Copy, _) => true,
            (Save, null or ModelFormat) => scope.IsNone,
            (SaveAs, null or ModelFormat) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path),
            (Template, null) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path),
            (Template, ModelFormat model) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path)
                && ModelFormat.Default with { Version = model.Version } == model,
            (Save or SaveAs or Template, Prompted or Func<ArchivableDictionary> or Func<RhinoDoc, FilePath, Fin<Unit>>) => false,
        };
}

public sealed record FileWritten(FilePath Path, Option<DocumentSave> Facts) {
    public IO<ContentHash> Hash => IO.lift(() => Conversions.Required(ContentHash.CreateFromFile(Path), subject: Path));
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

public sealed record ConversionOutput(WriteTarget Target, WriteFormat Format = default, Option<ObjectTarget> Scope = default);

public sealed record FileConversion(DocumentSource Source, params Seq<ConversionOutput> Outputs) {
    public Func<RhinoDoc, IO<Unit>> Prepare { get; init; } = static _ => IO.pure(unit);
}

public closed record ConversionProgress(int Index, int Count, FileConversion Item) {
    public sealed record Started(int Index, int Count, FileConversion Item) : ConversionProgress(Index, Count, Item);

    public sealed record Finished(int Index, int Count, FileConversion Item, Fin<Seq<FileWritten>> Result) : ConversionProgress(Index, Count, Item);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Exchange {

    // --- [PATHS]

    extension(FilePath path) {
        internal IO<FilePath> Existing => IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path).Map(_ => path));
    }

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction)
                && (info.IsLoaded || (info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent))))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

    // --- [READS]

    public static IO<Seq<Guid>> Read(
        RhinoDoc doc,
        FilePath path,
        ReadFormat format = default,
        bool scaleGeometry = true,
        ReadMode mode = ReadMode.Import,
        bool useScaleGeometry = true,
        bool allowHeadlessUi = false)
        => (from present in path.Existing
            from intent in IO.lift(Conversions.Known(mode))
            from reading in IO.lift(format.For(path))
            let next = RhinoObject.NextRuntimeSerialNumber
            from read in (intent, scaleGeometry, useScaleGeometry, allowHeadlessUi, reading) switch {
                (ReadMode.Import, true, true, false, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)),
                (ReadMode.Import, true, true, false, Func<ArchivableDictionary> options) => Calls.Accepted(() => doc.Import(path, options())),
                (_, _, _, _, Func<ArchivableDictionary> or Prompted) when RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                    => use(() => new FileReadOptions {
                        ImportMode = intent is ReadMode.Import,
                        InsertMode = intent is ReadMode.Insert,
                        ImportReferenceMode = intent is ReadMode.Reference,
                        OpenMode = intent is ReadMode.Open,
                        NewMode = intent is ReadMode.New,
                        BatchMode = reading is not Prompted,
                        UseScaleGeometry = useScaleGeometry,
                        ScaleGeometry = scaleGeometry,
                        AllowUserInterfaceWithHeadlessDocument = allowHeadlessUi,
                    })
                        .Bind(options => (reading is Func<ArchivableDictionary> dictionary
                                ? Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                                : IO.pure(unit))
                            .Bind(_ => Calls.Accepted(() => RhinoDoc.ReadFile(path, options))))
                        .Bracket(),
                (_, _, _, _, Func<ArchivableDictionary> or Prompted or Func<RhinoDoc, FilePath, Fin<Unit>> or null)
                    => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (doc.RuntimeSerialNumber, mode, scaleGeometry, useScaleGeometry, allowHeadlessUi, format))),
            }
            select Conversions.Rows(doc.Objects.AllObjectsSince(next > 0u ? next - 1u : 0u)).Map(static found => found.Id).Strict()).OnMainThread;

    // --- [WRITES]

    public static IO<FileWritten> Write(DocumentSource source, WriteTarget target, WriteFormat format = default, Option<ObjectTarget> scope = default)
        => IO.lift(() => format.Lowered).Bind(lowered => (source, target, lowered.Writing, scope.IsNone) switch {
            (DocumentSource.Holding held, WriteTarget.Copy copy, ModelFormat model, true) => Archived(held, copy.Path, model),
            (DocumentSource.Holding held, WriteTarget.SaveAs save, ModelFormat model, true) => Archived(held, save.Path, model),
            _ => source.Use(doc => (
                from path in IO.lift(() => target.Located(doc))
                from extension in lowered.Extensions.IsEmpty
                    ? FileTypeRow.Accepts([ModelFormat.Extension], path)
                        ? IO.pure(unit)
                        : FileTypes(PlugInType.FileExport)
                            .Bind(rows => IO.lift(Fault.Unless(rows.Exists(row => row.Accepts(path)), RhinoReason.Unsupported, path)))
                    : IO.lift(Fault.Unless(FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, format)))
                from supported in IO.lift((
                    Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(own => SaveDestination.Same(path, own)), RhinoReason.Unwritable, path),
                    Fault.Unless(target.Accepts(lowered.Writing, path, scope), RhinoReason.Unsupported, (target, format, scope)))
                    .Apply(static (_, _) => unit).As())
                from written in scope.Match(
                    Some: objects => Export(doc, path, target, lowered.Writing, objects),
                    None: () => Write(doc, path, target, lowered.Writing, None))
                select written).OnMainThread),
        });

    private static IO<FileWritten> Archived(DocumentSource.Holding held, FilePath path, ModelFormat format)
        => (from valid in IO.lift((
                    Fault.Unless(FileTypeRow.Accepts([ModelFormat.Extension], path), RhinoReason.Mismatched, (path, format)),
                    Fault.Unless(ModelFormat.Default with { Version = format.Version, RenderMeshes = format.RenderMeshes, PlugInData = format.PlugInData } == format,
                        RhinoReason.Unsupported, (held, format)))
                .Apply(static (_, _) => unit).As())
            from model in use(static () => new File3dm())
            from units in IO.lift(() => held.Units.Iter(units => (
                model.Settings.ModelUnits, model.Settings.ModelAbsoluteTolerance, model.Settings.ModelRelativeTolerance, model.Settings.ModelAngleToleranceRadians,
                model.Settings.ModelDistanceDisplayMode, model.Settings.ModelDistanceDisplayPrecision) = (
                units.Length, units.Tolerances.Absolute, units.Tolerances.Relative, units.Tolerances.Angle, units.Display, units.Precision)))
            from added in IO.lift(Fin<Seq<Unit>> () => Calls.Each(held.Members, Fin<Unit> (GeometryPair member, int index) =>
                Fault.Unless(model.Objects.Add(member.Geometry, member.Attributes.ValueUnsafe()) != Guid.Empty, RhinoReason.Declined, member.Geometry, index)))
            let options = new File3dmWriteOptions { SaveUserData = format.PlugInData }
            from version in IO.lift(() => format.Version.Iter(value => options.Version = value))
            from meshes in IO.lift(() => options.EnableRenderMeshes(ObjectType.AnyObject, format.RenderMeshes))
            from published in Archives.Write(model, path, Some(options))
            select new FileWritten(path, None)).Bracket();

    private static IO<FileWritten> Export(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, ObjectTarget objects)
        => (objects, writing) switch {
            (ObjectTarget.Definition definition, null) => ExportDefinition(doc, definition.Id, path).Map(_ => new FileWritten(path, None)),
            (ObjectTarget.Definition definition, _) => ThroughArchive(path, staging => ExportDefinition(doc, definition.Id, staging),
                copy => Write(copy, path, target, writing, None)),
            (_, Func<RhinoDoc, FilePath, Fin<Unit>>) => objects.In(doc).Bind(found => ExportWithWriter(doc, path, target, writing, found)),
            (_, ModelFormat or Prompted or Func<ArchivableDictionary> or null) =>
                objects.In(doc).Bind(found => WithSelection(doc, found, Write(doc, path, target, writing, Some(objects)))),
        };

    private static IO<Unit> ExportDefinition(RhinoDoc doc, Guid id, FilePath path)
        => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id))
            .Bind(definition => Calls.Accepted(() => doc.InstanceDefinitions.Export(definition.Index, path)));

    private static IO<FileWritten> ExportWithWriter(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, Seq<RhinoObject> objects) {
        bool subset = !objects.IsEmpty && objects.ForAll(static item => !item.IsHidden && !item.IsLocked && !item.IsReference);
        HashSet<Guid> ids = toHashSet(objects.Map(static item => item.Id));
        return ThroughArchive(path,
            staging => subset ? WithSelection(doc, objects, Archive(doc, staging, selected: true)) : Archive(doc, staging, selected: false),
            copy => subset ? Write(copy, path, target, writing, None) : Prune(copy, ids) >> Write(copy, path, target, writing, None));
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

    private static IO<Unit> Prune(RhinoDoc doc, HashSet<Guid> keep)
        => ObjectTarget.All.Every(ObjectType.AnyObject).In(doc).Bind(found =>
            IO.lift(() => Calls.Each(found.Filter(item => !item.IsInstanceDefinitionGeometry && !keep.Contains(item.Id)),
                (item, index) => Fault.Unless(doc.Objects.Delete(item, quiet: true, ignoreModes: true), RhinoReason.Declined, item.Id, index))).Map(unit));

    private static IO<FileWritten> Write(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, Option<ObjectTarget> scope)
        => (target, Native.Available, writing) switch {
            (WriteTarget.Template, _, ModelFormat template) => DocumentSave.Observed(doc, path, IO.lift(() => doc.SaveAsTemplate(path, template.Version.IfNone(0))), template: true),
            (WriteTarget.Template, _, null) => DocumentSave.Observed(doc, path, IO.lift(() => doc.SaveAsTemplate(path)), template: true),
            (_, _, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)).Map(_ => new FileWritten(path, None)),
            (_, var native, ModelFormat or Func<ArchivableDictionary> or Prompted or null) => (
                from options in use(() => new FileWriteOptions {
                    SuppressDialogBoxes = writing is not Prompted,
                    AllowUserInterfaceWithHeadlessDocument = writing is Prompted,
                    UpdateDocumentPath = target is WriteTarget.SaveAs or WriteTarget.Save,
                    WriteSelectedObjectsOnly = scope.IsSome,
                })
                from flags in writing switch {
                    ModelFormat format => IO.lift(() => format.Apply(options, native)),
                    Func<ArchivableDictionary> dictionary => Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                        .Map(static _ => default((rhino_write_flags Stated, rhino_write_flags Values))),
                    Prompted or null or Func<RhinoDoc, FilePath, Fin<Unit>> => IO.pure(default((rhino_write_flags Stated, rhino_write_flags Values))),
                }
                from written in native
                    ? DocumentSave.Written(doc, path, options, flags)
                    : DocumentSave.Observed(doc, path, IO.lift(() => doc.WriteFile(path, options)), scope, Some(options))
                select written).Bracket(),
        };

    // --- [CONVERSIONS]

    public static IO<Seq<Fin<Seq<FileWritten>>>> Convert(Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>> report, bool continueOnFailure = true)
        => items.FoldWhileM(
            Seq<Fin<Seq<FileWritten>>>(),
            (done, item) =>
                from unattended in IO.lift(static () => RhinoApp.IsRunningUnattended)
                from turned in unless(unattended, MainLoop.Turn).As()
                from started in report(new ConversionProgress.Started(done.Count, items.Count, item))
                from result in item.Source.Use(IO<Seq<FileWritten>> (RhinoDoc doc) => item.Prepare(doc)
                        .Bind(IO<Seq<FileWritten>> (Unit _) => item.Outputs.MapM(IO<FileWritten> (ConversionOutput output) =>
                            Write(doc, output.Target, output.Format, output.Scope))))
                    .Map(static written => Fin.Succ(written))
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<FileWritten>>(error)))
                from finished in report(new ConversionProgress.Finished(done.Count, items.Count, item, result))
                select done.Add(result),
            step => continueOnFailure || step.State.Last.ForAll(static result => result.IsSucc))
            .As()
            .OnMainThread;
}
