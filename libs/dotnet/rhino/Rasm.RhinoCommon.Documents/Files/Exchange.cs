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

    internal Fin<FilePath> Located(RhinoDoc doc)
        => this switch {
            Copy copy => copy.Path,
            SaveAs save => save.Path,
            Template template => template.Path,
            Save => Conversions.Present(doc.Path).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)).Bind(static path => FilePath.From(path)),
        };

    internal bool Accepts(Writing writing, FilePath path, Option<ObjectTarget> scope)
        => this switch {
            Copy => true,
            Save => scope.IsNone && (writing is null or ModelFormat),
            SaveAs => scope.IsNone && (writing is null or ModelFormat) && FileTypeRow.Accepts([ModelFormat.Extension], path),
            Template => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path) && (writing switch {
                null => true,
                ModelFormat model => ModelFormat.Default with { Version = model.Version } == model,
                Prompted or Func<ArchivableDictionary> or Func<RhinoDoc, FilePath, Fin<Unit>> => false,
            }),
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
                && (info.IsLoaded || info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent)))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

    // --- [READS]

    public static IO<Seq<Guid>> Read(
        RhinoDoc doc, FilePath path, ReadFormat format = default, UnitScaling scaling = UnitScaling.ToDocument, ReadMode mode = ReadMode.Import)
        => (from present in path.Existing
            from intent in IO.lift(Conversions.Known(mode))
            from units in IO.lift(Conversions.Known(scaling))
            from reading in IO.lift(format.For(path))
            let next = RhinoObject.NextRuntimeSerialNumber
            from read in (intent, units, reading) switch {
                (ReadMode.Import, UnitScaling.ToDocument, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)),
                (ReadMode.Import, UnitScaling.ToDocument, ArchivableDictionary options) => Products.Accepted(() => doc.Import(path, options)),
                (_, _, ArchivableDictionary or Prompted) when Conversions.Serial(RhinoDoc.ActiveDoc) == Some(doc.RuntimeSerialNumber)
                    => use(() => new FileReadOptions {
                            ImportMode = intent is ReadMode.Import,
                            InsertMode = intent is ReadMode.Insert,
                            ImportReferenceMode = intent is ReadMode.Reference,
                            BatchMode = reading is not Prompted,
                            UseScaleGeometry = true,
                            ScaleGeometry = units is UnitScaling.ToDocument,
                        })
                        .Bind(options => (reading is ArchivableDictionary dictionary
                                ? Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary))
                                : IO.pure(unit))
                            .Bind(_ => Products.Accepted(() => RhinoDoc.ReadFile(path, options))))
                        .Bracket(),
                (_, _, ArchivableDictionary or Prompted or Func<RhinoDoc, FilePath, Fin<Unit>> or null)
                    => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (doc.RuntimeSerialNumber, mode, scaling, format))),
            }
            select Conversions.Rows(doc.Objects.AllObjectsSince(next - 1u)).Map(static found => found.Id).Strict()).OnMainThread;

    // --- [WRITES]

    public static IO<FileWritten> Write(DocumentSource source, WriteTarget target, WriteFormat format = default, Option<ObjectTarget> scope = default)
        => IO.lift(() => format.Lowered).Bind(lowered => (source, target, lowered.Writing, scope.IsNone) switch {
            (DocumentSource.Holding held, WriteTarget.Copy copy, ModelFormat model, true) => Archived(held, copy.Path, model),
            (DocumentSource.Holding held, WriteTarget.SaveAs save, ModelFormat model, true) => Archived(held, save.Path, model),
            _ => source.Use(doc => (
                from path in IO.lift(() => target.Located(doc))
                from supported in IO.lift((
                    Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(own => SaveDestination.Same(path, own)), RhinoReason.Unwritable, path),
                    Fault.Unless(lowered.Extensions.IsEmpty || FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, format)),
                    Fault.Unless(target.Accepts(lowered.Writing, path, scope), RhinoReason.Unsupported, (target, format, scope)))
                    .Apply(static (_, _, _) => unit).As())
                from written in target is WriteTarget.Template
                    ? DocumentSave.Observed(doc, path, IO.lift(() => lowered.Writing is ModelFormat template
                        ? doc.SaveAsTemplate(path, template.Version.IfNone(0))
                        : doc.SaveAsTemplate(path)))
                    : scope.Match(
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
            from added in IO.lift(Fin<Seq<Unit>> () => Products.Each(held.Members, Fin<Unit> (GeometryPair member, int index) =>
                Fault.Unless(model.Objects.Add(member.Geometry, member.Attributes.ValueUnsafe()) != Guid.Empty, RhinoReason.Declined, member.Geometry, index)))
            let options = new File3dmWriteOptions { SaveUserData = format.PlugInData }
            from version in IO.lift(() => format.Version.Iter(value => options.Version = value))
            from meshes in IO.lift(() => options.EnableRenderMeshes(ObjectType.AnyObject, format.RenderMeshes))
            from published in Archives.Write(model, path, Some(options))
            select new FileWritten(path, None)).Bracket();

    private static IO<FileWritten> Export(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, ObjectTarget objects)
        => (objects, writing) switch {
            (ObjectTarget.Definition definition, null) =>
                from found in IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id))
                from exported in Products.Accepted(() => doc.InstanceDefinitions.Export(found.Index, path))
                select new FileWritten(path, None),
            (ObjectTarget.Definition, _) or (_, Func<RhinoDoc, FilePath, Fin<Unit>>) =>
                from found in objects.In(doc)
                from units in DocumentUnits.Read(doc)
                let members = found.Map(static item => new GeometryPair(item.Geometry, Some(item.Attributes))).Strict()
                from written in new DocumentSource.Holding(members, Some(units)).Use(copy => Write(copy, path, target, writing, None))
                select written,
            (_, ModelFormat or Prompted or Func<ArchivableDictionary> or null) =>
                objects.In(doc).Bind(found => use(Selection.Read(doc), before => before.Select(doc, SelectionChange.Replaced))
                    .Bind(_ => new Selection(found.Map(static item => (item.Id, ObjectSelection.Selected)), [], []).Select(doc, SelectionChange.Replaced)
                        .Bind(_ => Write(doc, path, target, writing, Some(objects))))
                    .Bracket()),
        };

    private static IO<FileWritten> Write(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, Option<ObjectTarget> scope)
        => (Native.Available, writing) switch {
            (_, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)).Map(_ => new FileWritten(path, None)),
            (false, ModelFormat { Textures.IsSome: true } model) when target is WriteTarget.SaveAs
                => DocumentSave.Observed(doc, path, IO.lift(() => model.SaveAs(doc, path))),
            (false, ModelFormat { Flags.Stated: not rhino_write_flags.none } model)
                => IO.fail<FileWritten>(Fault.Of(RhinoReason.Unavailable, model)),
            (var native, ModelFormat or Func<ArchivableDictionary> or Prompted or null) => use(() => new FileWriteOptions {
                    SuppressDialogBoxes = writing is not Prompted,
                    SuppressAllInput = writing is not Prompted,
                    AllowUserInterfaceWithHeadlessDocument = writing is Prompted,
                    UpdateDocumentPath = target is WriteTarget.SaveAs or WriteTarget.Save,
                    WriteSelectedObjectsOnly = scope.IsSome,
                })
                .Bind(options => (writing switch {
                    Func<ArchivableDictionary> dictionary => Products.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary())),
                    ModelFormat format => IO.lift(() => format.Apply(options)),
                    Prompted or null or Func<RhinoDoc, FilePath, Fin<Unit>> => IO.pure(unit),
                }).Bind(_ => native
                    ? DocumentSave.Written(doc, path, options, writing is ModelFormat held ? held.Flags : default)
                    : DocumentSave.Observed(doc, path, IO.lift(() => doc.WriteFile(path, options)), scope)))
                .Bracket(),
        };
}

public static class Batches {
    public static IO<Seq<Fin<Seq<FileWritten>>>> Run(Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>> report, OnFailure failure = OnFailure.Continue)
        => items.FoldWhileM(
            Seq<Fin<Seq<FileWritten>>>(),
            (Seq<Fin<Seq<FileWritten>>> done, FileConversion item) =>
                from turned in MainLoop.Turn
                from started in report(new ConversionProgress.Started(done.Count, items.Count, item))
                from result in item.Source.Use(IO<Seq<FileWritten>> (RhinoDoc doc) => item.Prepare(doc)
                        .Bind(IO<Seq<FileWritten>> (Unit _) => item.Outputs.MapM(IO<FileWritten> (ConversionOutput output) =>
                            Exchange.Write(doc, output.Target, output.Format, output.Scope))))
                    .Map(static written => Fin.Succ(written))
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<FileWritten>>(error)))
                from finished in report(new ConversionProgress.Finished(done.Count, items.Count, item, result))
                select done.Add(result),
            ((Seq<Fin<Seq<FileWritten>>> State, FileConversion Value) step) => failure is OnFailure.Continue || step.State.Last.ForAll(static result => result.IsSucc))
            .As()
            .OnMainThread;
}
