using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.Traversals;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<DataReason>>]
public closed partial record OutputFolder : IConvertible<string> {
    private const string DocumentMark = "//";

    public sealed record Absolute(FolderPath Folder) : OutputFolder;

    public sealed record BesideDocument(Seq<NamePart> Segments) : OutputFolder;

    [MethodShape]
    public static Fin<OutputFolder> Validated(string value)
        => value.StartsWith(DocumentMark, StringComparison.Ordinal)
            ? toSeq(value[DocumentMark.Length..].Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries))
                .Traverse(static segment => NamePart.From(segment))
                .As()
                .Map<OutputFolder>(static segments => new BesideDocument(segments))
            : FolderPath.From(value).Map<OutputFolder>(static folder => new Absolute(folder));

    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out OutputFolder? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(value, Validated, DataReason.Invalid);
        return rejection;
    }

    public string ToValue()
        => this switch {
            Absolute { Folder: var folder } => folder.To(),
            BesideDocument { Segments: var segments } => DocumentMark + string.Join('/', segments.Map(static segment => segment.To())),
        };

    public Fin<FolderPath> Of(Option<FilePath> document)
        => this switch {
            Absolute { Folder: var folder } => folder,
            BesideDocument { Segments: var segments } => document
                .ToFin(Fault.Of(RhinoReason.Missing, this))
                .Bind(path => FolderPath.From(Path.Join([path.Folder.To(), .. segments.Map(static segment => segment.To())]))),
        };
}

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<DataReason>>]
public closed partial record Stem : IConvertible<string> {
    public sealed record DocumentName : Stem;

    public sealed record Literal(NamePart Value) : Stem;

    [MethodShape]
    public static Fin<Stem> Validated(string value)
        => Conversions.Present(value).Match(
            Some: static named => NamePart.From(named).Map<Stem>(static part => new Literal(part)),
            None: static () => new DocumentName());

    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out Stem? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(value, Validated, DataReason.Invalid);
        return rejection;
    }

    public string ToValue()
        => this switch {
            DocumentName => "",
            Literal { Value: var part } => part.To(),
        };

    public Fin<NamePart> Of(Option<FilePath> document)
        => this switch {
            DocumentName => document.ToFin(Fault.Of(RhinoReason.Missing, this)).Bind(static path => NamePart.From(Path.GetFileNameWithoutExtension(path.To()))),
            Literal { Value: var part } => part,
        };
}

public sealed record FileOutput(OutputFolder Folder, Stem Stem, FileWriteMode Mode = FileWriteMode.CreateNew) {
    public Seq<NamePart> Scope { get; init; }

    public OutputVersioning Version { get; init; } = new OutputVersioning.Unversioned();

    public Option<OutputConvention> Convention { get; init; }

    public Fin<Seq<OutputName>> Names(FileExtension extension, int count)
        => count switch {
            < 0 => Fault.Of(RhinoReason.OutOfRange, count),
            0 => Seq<OutputName>(),
            1 => Seq(new OutputName(Scope, Version, [], None, extension)),
            _ => toSeq(Enumerable.Range(SequenceNumber.MinValue.To(), count))
                .Traverse(position => SequenceNumber.From(position).Map(number => new OutputName(Scope, Version, [], Some(number), extension)))
                .As(),
        };

    public IO<Seq<(OutputName Name, FilePath Path)>> Resolve(RhinoDoc doc, Seq<OutputName> names)
        => from document in IO.lift(() => Conversions.Present(doc.Path).Traverse(static path => FilePath.From(path)).As()).OnMainThread
           from place in IO.lift((Folder.Of(document), Stem.Of(document)).Apply(static (folder, stem) => (Folder: folder, Stem: stem)).As())
           from planned in OutputName.Plan(place.Folder, place.Stem, names, Convention, Mode)
           from created in unless(planned.IsEmpty, IO.lift(() => ignore(Directory.CreateDirectory(place.Folder)))
                   .MapFail(error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>()
                       ? Fault.Of(RhinoReason.Unwritable, place.Folder, inner: error)
                       : error))
               .As()
           select planned;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FileViewer {
    public static IO<Unit> Reveal(Seq<FilePath> files)
        => IO.lift(() => files switch {
            [] => unitIO,
            _ when OperatingSystem.IsMacOS() => Selected(files).OnMainThread,
            _ when OperatingSystem.IsWindows() => files.Distinct().MapM(static file => IO.lift(() => {
                using Process? window = Process.Start(new ProcessStartInfo("explorer.exe") { UseShellExecute = false, ArgumentList = { "/select,", file.To() } });
            })).Map(unit),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion)),
        }).Flatten();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Selected(Seq<FilePath> files)
        => files.Distinct().MapM(static file => use(() => NSUrl.FromFilename(file.To())))
            .Bind(urls => IO.lift(() => NSWorkspace.SharedWorkspace.ActivateFileViewer([.. urls]))).Bracket();
}
