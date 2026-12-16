using Rasm.Data.Files;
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
            .Filter(info => info.PlugInType.HasFlag(direction) && info.IsLoadProtected(out bool silently) is var _ && silently)
            .Bind(FileTypeRow.Of)
            .Strict());

    // --- [READS]

    public static IO<Seq<Guid>> Read(
        RhinoDoc doc, FilePath path, ReadFormat format = default, UnitScaling scaling = UnitScaling.ToDocument, ReadMode mode = ReadMode.Import)
        => (from present in path.Existing
            let next = RhinoObject.NextRuntimeSerialNumber
            from read in (mode, scaling, format.Reading) switch {
                (ReadMode.Import, UnitScaling.ToDocument, Reading.Direct { Read: var direct }) => IO.lift(() => direct(doc, path)),
                (ReadMode.Import, UnitScaling.ToDocument, Reading.Document { Options: var options }) => Products.Accepted(() => doc.Import(path, options)),
                (_, _, Reading.Document { Options: var options }) => Opened(doc, path, mode, scaling, options, batch: true),
                (_, _, Reading.Prompted) => Opened(doc, path, mode, scaling, new ArchivableDictionary(), batch: false),
                (_, _, Reading.Direct) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Mode: mode, Scaling: scaling, Format: format))),
            }
            from added in IO.lift(() => Conversions.Rows(doc.Objects.AllObjectsSince(next - 1u)).Map(static found => found.Id).Strict())
            select added).OnMainThread;

    private static IO<Unit> Opened(RhinoDoc doc, FilePath path, ReadMode mode, UnitScaling scaling, ArchivableDictionary dictionary, bool batch)
        => IO.lift(() => Fault.Unless(Conversions.Serial(RhinoDoc.ActiveDoc) == Some(doc.RuntimeSerialNumber), RhinoReason.Unsupported, doc.RuntimeSerialNumber))
            .Bind(_ => use(() => new FileReadOptions {
                ImportMode = mode is ReadMode.Import,
                InsertMode = mode is ReadMode.Insert,
                ImportReferenceMode = mode is ReadMode.Reference,
                BatchMode = batch,
                UseScaleGeometry = true,
                ScaleGeometry = scaling is UnitScaling.ToDocument,
            })
                .Bind(options => Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary))
                    .Bind(_ => Products.Accepted(() => RhinoDoc.ReadFile(path, options))))
                .Bracket());

    // --- [WRITES]

    public static IO<FileWritten> Write(DocumentSource source, WriteTarget target, WriteFormat format = default, Option<ObjectTarget> scope = default)
        => (source, target, format.Writing, scope.IsSome) switch {
            (DocumentSource.Holding held, WriteTarget.Copy { Path: var path }, Writing.Model { Format: var model }, false) => Archived(held, path, model),
            (DocumentSource.Holding held, WriteTarget.SaveAs { Path: var path }, Writing.Model { Format: var model }, false) => Archived(held, path, model),
            _ => source.Use(doc => Written(doc, target, format, scope)),
        };

    private static IO<FileWritten> Archived(DocumentSource.Holding held, FilePath path, ModelFormat format)
        => IO.lift((
                   Fault.Unless(FileTypeRow.Accepts([ModelFormat.Extension], path), RhinoReason.Mismatched, (Path: path, Format: format)),
                   Fault.Unless(
                       ModelFormat.Default with { Version = format.Version, RenderMeshes = format.RenderMeshes, PlugInData = format.PlugInData } == format,
                       RhinoReason.Unsupported,
                       (Source: held, Format: format)))
               .Apply(static (_, _) => unit)
               .As())
            .Bind(_ => use(static () => new File3dm())
               .Bind(model =>
                   from units in IO.lift(() => held.Units.Iter(units => (
                           model.Settings.ModelUnits, model.Settings.ModelAbsoluteTolerance, model.Settings.ModelRelativeTolerance, model.Settings.ModelAngleToleranceRadians,
                           model.Settings.ModelDistanceDisplayMode, model.Settings.ModelDistanceDisplayPrecision) = (
                           units.Length, units.Tolerances.Absolute, units.Tolerances.Relative, units.Tolerances.Angle, units.Display, units.Precision)))
                   from added in GeometryPair.WithAttributes(static () => new ObjectAttributes(), held.Members, IO<Seq<Unit>> (Seq<GeometryBase> geometry, Seq<ObjectAttributes> attributes) => IO.lift(Fin<Seq<Unit>> () => Products.Each(
                       geometry.Zip(attributes),
                       Fin<Unit> ((GeometryBase First, ObjectAttributes Second) pair, int index) => Fault.Unless(model.Objects.Add(pair.First, pair.Second) != Guid.Empty, RhinoReason.Declined, pair.First, index))))
                   let options = new File3dmWriteOptions { Version = format.Version.IfNone(0), SaveUserData = format.PlugInData }
                   from meshes in IO.lift(fun(() => options.EnableRenderMeshes(ObjectType.AnyObject, format.RenderMeshes)))
                   from published in Archives.Write(model, path, Some(options))
                   select new FileWritten(path, None))
               .Bracket());

    private static IO<FileWritten> Written(RhinoDoc doc, WriteTarget target, WriteFormat format, Option<ObjectTarget> scope)
        => from path in IO.lift(() => Located(doc, target))
           from refused in IO.lift((
                   Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(own => Same(path, own)), RhinoReason.Unwritable, path),
                   Fault.Unless(format.Extensions.IsEmpty || FileTypeRow.Accepts(format.Extensions, path), RhinoReason.Mismatched, (Path: path, Format: format)),
                   Fault.Unless(Paired(target, format, path, scope.IsSome), RhinoReason.Unsupported, (Target: target, Format: format, Scope: scope)))
               .Apply(static (_, _, _) => unit)
               .As())
           from written in target switch {
               WriteTarget.Template => Observed(doc, path, selected: false, () => (format.Writing switch {
                   Writing.Model { Format.Version: var version } => version,
                   Writing.Document or Writing.Prompted or Writing.Direct => Option<int>.None,
               }).Match(Some: version => doc.SaveAsTemplate(path, version), None: () => doc.SaveAsTemplate(path))),
               WriteTarget.Copy or WriteTarget.SaveAs or WriteTarget.Save => scope.Match(
                   Some: objects => (format.Writing, objects) switch {
                       (Writing.Document { Options.Count: 0 }, ObjectTarget.Definition { Id: var id }) => Exported(doc, path, id),
                       (Writing.Document or Writing.Prompted or Writing.Model or Writing.Direct, ObjectTarget.Definition)
                           or (Writing.Direct, _) => Held(doc, objects, copy => Unscoped(copy, path, target, format.Writing)),
                       (Writing.Document or Writing.Prompted or Writing.Model, _) => Selected(doc, objects, Optioned(doc, path, target, format.Writing, selected: true)),
                   },
                   None: () => Unscoped(doc, path, target, format.Writing)),
           }
           select written;

    private static IO<FileWritten> Unscoped(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing)
        => writing switch {
            Writing.Direct { Write: var direct } => IO.lift(() => direct(doc, path)).Map(_ => new FileWritten(path, None)).OnMainThread,
            Writing.Document or Writing.Prompted or Writing.Model => Optioned(doc, path, target, writing, selected: false),
        };

    private static IO<FileWritten> Exported(RhinoDoc doc, FilePath path, Guid definition)
        => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition, ignoreDeletedInstanceDefinitions: true), subject: definition))
            .Bind(found => Products.Accepted(() => doc.InstanceDefinitions.Export(found.Index, path)))
            .Map(_ => new FileWritten(path, None))
            .OnMainThread;

    private static IO<FileWritten> Held(RhinoDoc doc, ObjectTarget objects, Func<RhinoDoc, IO<FileWritten>> write)
        => from found in objects.In(doc)
           from units in DocumentUnits.Read(doc)
           from written in new DocumentSource.Holding(found.Map(static item => new GeometryPair(item.Geometry, Some(item.Attributes))), Some(units)).Use(write)
           select written;

    private static IO<FileWritten> Optioned(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, bool selected)
        => use(() => new FileWriteOptions {
            SuppressDialogBoxes = writing is not Writing.Prompted,
            SuppressAllInput = writing is not Writing.Prompted,
            AllowUserInterfaceWithHeadlessDocument = writing is Writing.Prompted,
            UpdateDocumentPath = target is WriteTarget.SaveAs or WriteTarget.Save,
            WriteSelectedObjectsOnly = selected,
        })
            .Bind(options => (writing switch {
                Writing.Document { Options: var held } => Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(held)),
                Writing.Model { Format: var model } => model.Lower(options),
                Writing.Prompted or Writing.Direct => IO.pure(unit),
            })
                .Bind(_ => (Native.Available, writing, target) switch {
                    (true, Writing.Model { Format.Flags: var flags }, _) => DocumentSave.Written(doc, path, options, flags)
                        .Bind(written => Finished(path, written.Accepted, written.Facts)),
                    (true, Writing.Document or Writing.Prompted or Writing.Direct, _) => DocumentSave.Written(doc, path, options, default)
                        .Bind(written => Finished(path, written.Accepted, written.Facts)),
                    (false, Writing.Model { Format: var model }, WriteTarget.SaveAs)
                        when model.Textures.IsSome && model.RenderMeshes == model.PreviewImage && ModelFormat.Default with {
                            Version = model.Version,
                            Compressed = model.Compressed,
                            GeometryOnly = model.GeometryOnly,
                            RenderMeshes = model.RenderMeshes,
                            PreviewImage = model.PreviewImage,
                            Textures = model.Textures,
                            PlugInData = model.PlugInData,
                        } == model
                        => Observed(doc, path, selected, () => doc.SaveAs(
                            path,
                            model.Version.IfNone(options.FileVersion),
                            saveSmall: !model.RenderMeshes,
                            saveTextures: model.Textures.Exists(static stated => stated),
                            saveGeometryOnly: model.GeometryOnly,
                            savePluginData: model.PlugInData,
                            useCompression: model.Compressed)),
                    (false, Writing.Model { Format: { Flags.Stated: not rasm_rhino_write_flags.none } model }, _) => IO.fail<FileWritten>(Fault.Of(RhinoReason.Unavailable, model)),
                    (false, Writing.Document or Writing.Prompted or Writing.Model or Writing.Direct, _) => Observed(doc, path, selected, () => doc.WriteFile(path, options)),
                }))
            .Bracket();

    private static IO<FileWritten> Selected(RhinoDoc doc, ObjectTarget objects, IO<FileWritten> write)
        => from before in Selection.Read(doc)
           from found in objects.In(doc)
           from chosen in new Selection(found.Map(static item => (item.Id, ObjectSelection.Selected)), [], []).Select(doc, SelectionChange.Replaced)
           from written in write.Ensuring(before.Select(doc, SelectionChange.Replaced))
           select written;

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

    private static bool Paired(WriteTarget target, WriteFormat format, FilePath path, bool scoped)
        => (target, scoped) switch {
            (WriteTarget.Copy, _) => true,
            (WriteTarget.Save or WriteTarget.SaveAs or WriteTarget.Template, true) => false,
            (WriteTarget.Save, false) => format is null or ModelFormat,
            (WriteTarget.SaveAs, false) => format is ModelFormat || (format is null && FileTypeRow.Accepts([ModelFormat.Extension], path)),
            (WriteTarget.Template, false) => format.Writing is Writing.Model { Format: var model }
                ? ModelFormat.Default with { Version = model.Version } == model
                : format is null && FileTypeRow.Accepts([ModelFormat.Extension], path),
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
                        .Use(IO<Seq<FileWritten>> (RhinoDoc doc) => row.Item.Prepare(doc).Bind(IO<Seq<FileWritten>> (Unit _) => row.Item.Outputs.MapM(IO<FileWritten> (ConversionOutput output) => Exchange.Write(doc, output.Target, output.Format, output.Scope))))
                        .Map(static written => Fin.Succ(written))
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<FileWritten>>(error)))
                    from finished in report(new ConversionProgress.Finished(row.Index, items.Count, row.Item, result))
                    select done.Add(result),
            })
            .OnMainThread;
}
