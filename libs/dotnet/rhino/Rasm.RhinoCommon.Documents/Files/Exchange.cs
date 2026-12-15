using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UnitScaling { ToDocument, None }

public enum ReadMode { Import, Insert, Reference }

public enum OnFailure { Continue, Stop }

// --- [MODELS] --------------------------------------------------------------------------

public closed record WriteTarget {
    public sealed record Copy(FilePath Path) : WriteTarget;

    public sealed record SaveAs(FilePath Path) : WriteTarget;

    public sealed record Save : WriteTarget;

    public sealed record Template(FilePath Path) : WriteTarget;

    public static implicit operator WriteTarget(FilePath path) => new Copy(path);
}

public sealed record FileWritten(FilePath Path, Option<DocumentSave> Facts) {
    public IO<ContentHash> Hash => IO.lift(() => ContentHash.CreateFromFile(Path));
}

public sealed record FileTypeRow(Guid PlugIn, string Description, Seq<FileExtension> Extensions) {
    public bool Accepts(FilePath path)
        => path.Extension.Exists(extension => Extensions.Exists(accepted => string.Equals(accepted.To(), extension.To(), StringComparison.OrdinalIgnoreCase)));

    public static Seq<FileTypeRow> Of(PlugInInfo info)
        => toSeq(info.FileTypeDescriptions)
            .Zip(toSeq(info.FileTypeExtensions), (description, patterns) => new FileTypeRow(
                info.Id,
                description,
                toSeq(patterns.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                    .Choose(static pattern => FileExtension.From(pattern.TrimStart('*')).ToOption())
                    .Strict()))
            .Strict();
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

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction) && info.IsLoadProtected(out bool silently) is var _ && silently)
            .Bind(FileTypeRow.Of)
            .Strict());

    // --- [READS]

    public static IO<Seq<Guid>> Read(
        RhinoDoc doc, FilePath path, ReadFormat format = default, UnitScaling scaling = UnitScaling.ToDocument, ReadMode mode = ReadMode.Import)
        => from present in IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path))
           from next in IO.lift(static () => RhinoObject.NextRuntimeSerialNumber)
           from read in (mode, scaling, format.Reading) switch {
               (ReadMode.Import, UnitScaling.ToDocument, Reading.Direct direct) => IO.lift(() => direct.Read(doc, path)),
               (ReadMode.Import, UnitScaling.ToDocument, Reading.Document { Dialogs: false } document) => Products.Accepted(() => doc.Import(path, document.Options)),
               (_, _, Reading.Document document) => Opened(doc, path, mode, scaling, document),
               (_, _, Reading.Direct) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Mode: mode, Scaling: scaling, Format: format))),
           }
           from added in IO.lift(() => Conversions.Rows(doc.Objects.AllObjectsSince(next - 1u)).Map(static found => found.Id).Strict())
           select added;

    private static IO<Unit> Opened(RhinoDoc doc, FilePath path, ReadMode mode, UnitScaling scaling, Reading.Document document)
        => from active in IO.lift(() => Fault.Unless(Conversions.Serial(RhinoDoc.ActiveDoc) == Some(doc.RuntimeSerialNumber), RhinoReason.Unsupported, doc.RuntimeSerialNumber))
           from read in use(() => new FileReadOptions {
               ImportMode = mode is ReadMode.Import,
               InsertMode = mode is ReadMode.Insert,
               ImportReferenceMode = mode is ReadMode.Reference,
               BatchMode = !document.Dialogs,
               UseScaleGeometry = true,
               ScaleGeometry = scaling is UnitScaling.ToDocument,
           })
               .Bind(options => Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(document.Options))
                   .Bind(_ => Products.Accepted(() => RhinoDoc.ReadFile(path, options))))
               .Bracket()
           select read;

    // --- [WRITES]

    public static IO<FileWritten> Write(DocumentSource source, WriteTarget target, WriteFormat format = default, Option<ObjectTarget> scope = default)
        => (source, target, format.Writing, scope.IsSome) switch {
            (DocumentSource.Holding held, WriteTarget.Copy { Path: var path }, Writing.Model model, false) => Archived(held, path, model.Format),
            (DocumentSource.Holding held, WriteTarget.SaveAs { Path: var path }, Writing.Model model, false) => Archived(held, path, model.Format),
            _ => source.Use(doc => Written(doc, target, format, scope)),
        };

    private static IO<FileWritten> Archived(DocumentSource.Holding held, FilePath path, ModelFormat format)
        => from mapped in IO.lift(Fault.Unless(
               format with { Version = ModelFormat.Default.Version, RenderMeshes = ModelFormat.Default.RenderMeshes, PlugInData = ModelFormat.Default.PlugInData } == ModelFormat.Default,
               RhinoReason.Unsupported,
               (Source: held, Format: format)))
           from written in use(static () => new File3dm())
               .Bind(model =>
                   from units in IO.lift(() => held.Units.Iter(units => {
                       model.Settings.ModelUnits = units.Length;
                       model.Settings.ModelAbsoluteTolerance = units.Tolerances.Absolute;
                       model.Settings.ModelRelativeTolerance = units.Tolerances.Relative;
                       model.Settings.ModelAngleToleranceRadians = units.Tolerances.Angle;
                       model.Settings.ModelDistanceDisplayMode = units.Display;
                       model.Settings.ModelDistanceDisplayPrecision = units.Precision;
                   }))
                   from added in GeometryPair.WithAttributes(static () => new ObjectAttributes(), held.Members, (geometry, attributes) => IO.lift(() => Products.Each(
                       geometry.Zip(attributes),
                       (pair, index) => Fault.Unless(model.Objects.Add(pair.First, pair.Second) != Guid.Empty, RhinoReason.Declined, pair.First, index))))
                   from options in IO.lift(() => new File3dmWriteOptions { Version = format.Version.IfNone(0), SaveUserData = format.PlugInData })
                   from meshes in IO.lift(fun(() => options.EnableRenderMeshes(ObjectType.AnyObject, format.RenderMeshes)))
                   from published in Archives.Write(model, path, Some(options))
                   select new FileWritten(path, None))
               .Bracket()
           select written;

    private static IO<FileWritten> Written(RhinoDoc doc, WriteTarget target, WriteFormat format, Option<ObjectTarget> scope)
        => from path in IO.lift(() => Located(doc, target))
           from refused in IO.lift(() => (
                   Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(own => Same(path, own)), RhinoReason.Unwritable, path),
                   Fault.Unless(
                       format.Extensions.IsEmpty || path.Extension.Exists(extension => format.Extensions.Exists(accepted =>
                           string.Equals(accepted.To(), extension.To(), StringComparison.OrdinalIgnoreCase))),
                       RhinoReason.Mismatched,
                       (Path: path, Format: format)),
                   Fault.Unless(Paired(target, format, path), RhinoReason.Unsupported, (Target: target, Format: format)))
               .Apply(static (_, _, _) => unit)
               .As())
           from written in (target, format.Writing) switch {
               (WriteTarget.Template, var writing) => Templated(doc, path, writing),
               (_, Writing.Direct direct) => scope.Match(
                       Some: objects =>
                           from found in objects.In(doc)
                           from units in DocumentUnits.Read(doc)
                           from written in new DocumentSource.Holding(found.Map(static item => new GeometryPair(item.Geometry, Some(item.Attributes))), Some(units))
                               .Use(copy => IO.lift(() => direct.Write(copy, path)))
                           select written,
                       None: () => IO.lift(() => direct.Write(doc, path)))
                   .Map(_ => new FileWritten(path, None)),
               (_, var writing) => Selected(doc, scope, Optioned(doc, path, target, writing, scope.IsSome)),
           }
           select written;

    private static IO<FileWritten> Templated(RhinoDoc doc, FilePath path, Writing writing)
        => writing switch {
            Writing.Model { Format: var format } when format with { Version = ModelFormat.Default.Version } != ModelFormat.Default
                => IO.fail<FileWritten>(Fault.Of(RhinoReason.Unsupported, (Target: path, Format: format))),
            Writing.Model { Format: var format } => Observed(doc, path, selected: false, () => format.Version.Match(
                Some: version => doc.SaveAsTemplate(path, version),
                None: () => doc.SaveAsTemplate(path))),
            Writing.Document or Writing.Direct => Observed(doc, path, selected: false, () => doc.SaveAsTemplate(path)),
        };

    private static IO<FileWritten> Optioned(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, bool selected)
        => use(() => new FileWriteOptions {
            SuppressDialogBoxes = writing is not Writing.Document { Dialogs: true },
            SuppressAllInput = writing is not Writing.Document { Dialogs: true },
            AllowUserInterfaceWithHeadlessDocument = writing is Writing.Document { Dialogs: true },
            UpdateDocumentPath = target is WriteTarget.SaveAs or WriteTarget.Save,
            WriteSelectedObjectsOnly = selected,
        })
            .Bind(options => Lowered(options, writing).Bind(_ => (Native.Available, writing, target) switch {
                (true, var held, _) => DocumentSave.Written(doc, path, options, held switch {
                    Writing.Model { Format.Flags: var flags } => flags,
                    Writing.Document or Writing.Direct => (rasm_rhino_write_flags.none, rasm_rhino_write_flags.none),
                })
                    .Bind(written => Finished(path, written.Accepted, written.Facts)),
                (false, Writing.Model { Format: { Textures.IsSome: true, TemporaryFile.IsNone: true, Autosave.IsNone: true } format }, WriteTarget.SaveAs)
                    => Observed(doc, path, selected, () => doc.SaveAs(
                        path,
                        format.Version.IfNone(options.FileVersion),
                        saveSmall: !format.RenderMeshes,
                        saveTextures: format.Textures.Exists(static on => on),
                        saveGeometryOnly: format.GeometryOnly,
                        savePluginData: format.PlugInData,
                        useCompression: format.Compressed)),
                (false, Writing.Model { Format.Flags.Stated: not rasm_rhino_write_flags.none } held, _) => IO.fail<FileWritten>(Fault.Of(RhinoReason.Unavailable, held)),
                (false, _, _) => Observed(doc, path, selected, () => doc.WriteFile(path, options)),
            }))
            .Bracket();

    private static IO<Unit> Lowered(FileWriteOptions options, Writing writing)
        => writing switch {
            Writing.Document document => Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(document.Options)),
            Writing.Model { Format: var format } => IO.lift(() => {
                options.UseCompression = format.Compressed;
                options.WriteGeometryOnly = format.GeometryOnly;
                options.IncludeRenderMeshes = format.RenderMeshes;
                options.IncludePreviewImage = format.PreviewImage;
                options.IncludeBitmapTable = format.Bitmaps;
                options.WriteUserData = format.PlugInData;
                options.IncludeHistory = format.History;
                options.CreateBackupFiles = format.Backups.IsSome;
                format.Version.Iter(version => options.FileVersion = version);
                format.Placement.Iter(placement => options.Xform = placement);
                format.Backups.Iter(backups => {
                    options.CreateOtherBackupFiles = backups.OtherFormats;
                    backups.Folder.Iter(folder => options.BackupFileFolder = folder);
                });
            }),
            Writing.Direct => IO.pure(unit),
        };

    private static IO<T> Selected<T>(RhinoDoc doc, Option<ObjectTarget> scope, IO<T> body)
        => scope.Match(
            Some: objects =>
                from before in Selection.Read(doc)
                from found in objects.In(doc)
                from chosen in new Selection(found.Map(static item => (item.Id, ObjectSelection.Selected)), [], []).Select(doc, SelectionChange.Replaced)
                from written in body.Finally(before.Select(doc, SelectionChange.Replaced))
                select written,
            None: () => body);

    private static IO<FileWritten> Observed(RhinoDoc doc, FilePath path, bool selected, Func<bool> write)
        => (from captured in atomIO(Option<DocumentSave>.None)
            from attached in DocumentEvents.Saved.In(doc).Within(save => captured
                .SwapIO(held => held || Conversions.Present(!save.Automatic && Same(path, save.Destination), save))
                .Map(static _ => unit))
            from accepted in IO.lift(write)
            from written in Finished(path, accepted, captured.Value.IfNone(() => new DocumentSave(
                doc.RuntimeSerialNumber, new SaveDestination.Reported(path), Automatic: false, selected, Batch: false, None, None)))
            select written)
            .Bracket()
            .OnMainThread;

    private static IO<FileWritten> Finished(FilePath path, bool accepted, DocumentSave facts)
        => IO.lift(Fault.Unless(accepted && !facts.State.Exists(static state => state is WriteState.Failed), RhinoReason.Unwritable, facts)
            .Map(_ => new FileWritten(path, Some(facts))));

    private static Fin<FilePath> Located(RhinoDoc doc, WriteTarget target)
        => target switch {
            WriteTarget.Copy { Path: var path } => path,
            WriteTarget.SaveAs { Path: var path } => path,
            WriteTarget.Template { Path: var path } => path,
            WriteTarget.Save => Conversions.Present(doc.Path).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)).Bind(static held => FilePath.From(held)),
        };

    private static bool Paired(WriteTarget target, WriteFormat format, FilePath path)
        => (target, format) switch {
            (WriteTarget.Copy, _) or (_, ModelFormat) or (WriteTarget.Save, null) => true,
            (WriteTarget.SaveAs or WriteTarget.Template, null) => ModelFormat.Accepts(path),
            _ => false,
        };

    private static bool Same(FilePath target, SaveDestination destination)
        => destination switch {
            SaveDestination.Document { Path: var held } => Same(target, held),
            SaveDestination.Export { Path: var held } => Same(target, held),
            SaveDestination.Template { Path: var held } => Same(target, held),
            SaveDestination.Reported { Path: var held } => Same(target, held),
            SaveDestination.Clipboard => false,
        };

    private static bool Same(FilePath target, string held)
        => Path.IsPathFullyQualified(held)
            && string.Equals(target.To(), Path.GetFullPath(held), OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase);
}

public static class Batches {
    public static IO<Seq<Fin<Seq<FileWritten>>>> Run(Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>> report, OnFailure failure = OnFailure.Continue)
        => items
            .Map(static (item, index) => (Item: item, Index: index))
            .FoldM(Seq<Fin<Seq<FileWritten>>>(), (done, row) => (failure, done.Exists(static result => result.IsFail)) switch {
                (OnFailure.Stop, true) => IO.pure(done),
                (OnFailure.Stop, false) or (OnFailure.Continue, _) =>
                    from turned in MainLoop.Turn
                    from started in report(new ConversionProgress.Started(row.Index, items.Count, row.Item))
                    from result in row.Item.Source
                        .Use(doc => row.Item.Prepare(doc).Bind(_ => row.Item.Outputs.MapM(output => Exchange.Write(doc, output.Target, output.Format, output.Scope))))
                        .Map(static written => Fin.Succ(written))
                        .Catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<FileWritten>>(error)))
                        .As()
                    from finished in report(new ConversionProgress.Finished(row.Index, items.Count, row.Item, result))
                    select done.Add(result),
            })
            .OnMainThread;
}
