using System.Reflection;
using System.Runtime.CompilerServices;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Document.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class InputPath {
    public static Fin<InputPath> Of(string path) => Existing(path, File.Exists).Map(static held => new InputPath(held));

    internal static Fin<string> Existing(string path, Func<string, bool> exists)
        => path switch {
            _ when !Path.IsPathFullyQualified(path) => Fault.Of(RhinoReason.Unqualified, path),
            _ when !exists(path) => Fault.Of(RhinoReason.Missing, path),
            _ => path,
        };
}

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FolderPath {
    public static Fin<FolderPath> Of(string path) => InputPath.Existing(path, Directory.Exists).Map(static held => new FolderPath(held));

    public static Fin<FolderPath> Installed(Assembly assembly)
        => Optional(Path.GetDirectoryName(assembly.Location)).ToFin(Fault.Of(RhinoReason.Missing, assembly.Location)).Bind(Of);
}

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class OutputPath {
    public string Folder => Path.GetDirectoryName(_value.AsSpan()).ToString();

    public static Fin<OutputPath> Of(string path)
        => Path.IsPathFullyQualified(path) && !Path.GetFileName(path.AsSpan()).IsEmpty ? new OutputPath(path) : Fault.Of(RhinoReason.Unqualified, path);
}

public sealed record FileTypeRow(Guid PlugInId, string Description, Seq<string> Extensions) {
    public bool Accepts(string path)
        => Path.GetExtension(path) is var named && Extensions.Exists(extension => string.Equals(extension, named, StringComparison.OrdinalIgnoreCase));

    public static Seq<FileTypeRow> Of(PlugInInfo info)
        => toSeq(info.FileTypeDescriptions)
            .Zip(toSeq(info.FileTypeExtensions), (description, patterns) => new FileTypeRow(
                info.Id,
                description,
                toSeq(patterns.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)).Map(static pattern => pattern.TrimStart('*')).Strict()))
            .Strict();
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record StepOutcome {
    public sealed record Imported(Seq<Guid> Objects) : StepOutcome;

    public sealed record Written(string Path, ContentHash Content) : StepOutcome;

    public sealed record Edited : StepOutcome;

    public sealed record Unchanged : StepOutcome;

    public static IO<StepOutcome> Import<T>(RhinoDoc document, IO<T> import)
        => from next in IO.lift(static () => RhinoObject.NextRuntimeSerialNumber)
           from _ in import
           from added in IO.lift(() => Conversions.Rows(document.Objects.AllObjectsSince(next - 1u)).Map(static item => item.Id).Strict())
           select (StepOutcome)new Imported(added);

    public static IO<StepOutcome> Write(string path, Func<string, IO<Unit>> write) => Save(write(path).Map(_ => Some(path)));

    public static IO<StepOutcome> Save(IO<Option<string>> save)
        => save.Bind(static written => IO.lift(() => written.Match<StepOutcome>(Some: static path => new Written(path, ContentHash.CreateFromFile(path)), None: static () => new Unchanged())));
}

// --- [ERRORS] --------------------------------------------------------------------------

public sealed record WriteRefused(string Path, Option<DocumentSave> Facts) : Expected("", 0) {
    public override string Message
        => string.Join(' ', [
            Path,
            RhinoReason.Unwritable.Message,
            .. Facts.Bind(static facts => facts.State).Map(static state => $"(Rhino write state {state})").ToSeq(),
            .. Facts.Bind(static facts => facts.Failure).Map(static failure =>
                $"(Rhino write reason {failure.Code}{(failure.Description.Length is 0 ? "" : $" {failure.Description}")})").ToSeq(),
            .. Facts.Bind(static facts => facts.Destination is SaveDestination.Export format ? format.Format : None).Map(static format =>
                $"(exporter {format.PlugInId}, format {format.Index})").ToSeq(),
        ]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Exchange {

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => {
                info.IsLoadProtected(out bool loadSilently);
                return info.PlugInType.HasFlag(direction) && loadSilently;
            })
            .Bind(FileTypeRow.Of)
            .Strict());

    // --- [READS]

    public static IO<Committed<Unit>> Import(RhinoDoc doc, InputPath path, RedrawPolicy redraw, Option<ArchivableDictionary> options)
        => Recorded(doc, path, redraw, Products.Accepted(() => doc.Import(path, options.ValueUnsafe())));

    public static IO<Committed<Unit>> Import<TOptions>(
        RhinoDoc doc, InputPath path, RedrawPolicy redraw, Func<string, RhinoDoc, TOptions, bool> reader, Func<FileReadOptions, TOptions> options,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Recorded(doc, path, redraw, use(static () => new FileReadOptions { ImportMode = true, BatchMode = true }).Bind(fileOptions => Products.Accepted(() => reader(path, doc, options(fileOptions)), member, line)).Bracket());

    public static IO<Committed<Unit>> ReadFile(RhinoDoc active, InputPath path, RedrawPolicy redraw, Action<FileReadOptions> mode)
        => IO.lift(() => Fault.Unless(Conversions.Serial(RhinoDoc.ActiveDoc) == Some(active.RuntimeSerialNumber), RhinoReason.Unavailable, active.RuntimeSerialNumber)) >> Recorded(active, path, redraw,
            use(static () => new FileReadOptions { BatchMode = true }).Bind(fileOptions => IO.lift(() => mode(fileOptions)) >> Products.Accepted(() => RhinoDoc.ReadFile(path, fileOptions))).Bracket());

    // --- [WRITES]

    public static IO<Unit> Export<TOptions>(
        RhinoDoc doc, OutputPath path, Func<string, RhinoDoc, TOptions, WriteFileResult> writer, Func<FileWriteOptions, TOptions> options,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Written(doc, path, fileOptions => IO.lift(() => writer(path, doc, options(fileOptions)) switch {
            WriteFileResult.Success => Fin.Succ(unit),
            WriteFileResult.Cancel => Errors.Cancelled,
            WriteFileResult.Failure => Fault.Of(RhinoReason.Declined, (member, line)),
        }));

    public static IO<Option<DocumentSave>> WriteFile(RhinoDoc doc, OutputPath path, Action<FileWriteOptions> options)
        => Written(doc, path, fileOptions => IO.lift(() => options(fileOptions)) >> WriteFile(doc, path, fileOptions));

    public static IO<Option<string>> Save(RhinoDoc doc)
        => IO.lift(() => doc.Modified || doc.IsHeadless).Bind(pending => pending
            ? from titled in IO.lift(() => Conversions.Required(Conversions.Present(doc.Path)))
              from saved in Written(doc, titled, fileOptions => IO.lift(() => {
                  fileOptions.UpdateDocumentPath = true;
                  fileOptions.WriteSelectedObjectsOnly = false;
              }) >> WriteFile(doc, titled, fileOptions))
              select Some(titled)
            : IO.pure(Option<string>.None));

    // --- [OPTIONS]

    private static IO<Committed<Unit>> Recorded(RhinoDoc doc, InputPath path, RedrawPolicy redraw, IO<Unit> read)
        => Commits.Commit(doc, Path.GetFileName(path), redraw, read);

    private static IO<T> Written<T>(RhinoDoc doc, string path, Func<FileWriteOptions, IO<T>> write)
        => IO.lift(() => Writable(doc, path)) >> use(static () => new FileWriteOptions { SuppressAllInput = true, SuppressDialogBoxes = true }).Bind(write).Bracket();

    private static IO<Option<DocumentSave>> WriteFile(RhinoDoc doc, string path, FileWriteOptions options)
        => IO.lift(() => Native.Available
            ? DocumentSaves.RunWrite(doc, path, options).Bind(result => WriteOutcome(path, result.Accepted, Some(result.Facts)))
            : ObservedWrite(doc, path, () => doc.WriteFile(path, options))).Flatten();

    private static IO<Option<DocumentSave>> ObservedWrite(RhinoDoc doc, string path, Func<bool> write)
        => (from captured in atomIO(Option<DocumentSave>.None)
            from attached in DocumentSaves.Saved.Choose(save => Conversions.Present(
                    save.Document.RuntimeSerialNumber == doc.RuntimeSerialNumber && !save.Automatic
                    && save.Destination.FilePath.Exists(file => SameFile(file, path)), save))
                .Observe(save => captured.Swap(_ => Some(save)))
            from accepted in IO.lift(write)
            from status in WriteOutcome(path, accepted, captured.Value)
            select status).Bracket().OnUiThread();

    private static IO<Option<DocumentSave>> WriteOutcome(string path, bool accepted, Option<DocumentSave> facts)
        => accepted && !facts.Exists(static save => save.State == Some(WriteState.Failed))
            ? IO.pure(facts)
            : IO.fail<Option<DocumentSave>>(new WriteRefused(path, facts));

    private static Fin<Unit> Writable(RhinoDoc doc, string target)
        => Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(held => SameFile(held, target)), RhinoReason.Unwritable, target);

    private static bool SameFile(string left, string right)
        => Path.IsPathFullyQualified(left) && Path.IsPathFullyQualified(right)
            && string.Equals(Path.GetFullPath(left), Path.GetFullPath(right), OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase);
}
