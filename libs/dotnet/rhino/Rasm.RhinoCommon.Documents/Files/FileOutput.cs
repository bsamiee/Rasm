using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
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
    public sealed record DocumentName : Stem {
        public bool FallbackToTitle { get; init; }
    }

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

    public Fin<NamePart> Of(Option<FilePath> document) => Of(document, None);

    public Fin<NamePart> Of(Option<FilePath> document, Option<string> title)
        => this switch {
            DocumentName { FallbackToTitle: true } => document.Match(
                Some: static path => NamePart.From(Path.GetFileNameWithoutExtension(path.To())),
                None: () => title.ToFin(Fault.Of(RhinoReason.Missing, this)).Bind(static name => NamePart.From(Path.GetFileNameWithoutExtension(name)))),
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

    public IO<(FolderPath Folder, Seq<(OutputName Name, FilePath Path)> Files)> Plan(RhinoDoc doc, Seq<OutputName> names)
        => from location in IO.lift(() => (Path: Conversions.Present(doc.Path), Title: Conversions.Present(doc.Name))).OnMainThread
           from document in IO.lift(location.Path.Traverse(static path => FilePath.From(path)).As())
           from place in IO.lift((Folder.Of(document), Stem.Of(document, location.Title)).Apply(static (folder, stem) => (Folder: folder, Stem: stem)).As())
           from planned in OutputName.Plan(place.Folder, place.Stem, names, Convention, Mode)
           select (place.Folder, planned);

    public static IO<Unit> EnsureFolder(FolderPath folder)
        => Archives.OffThread(IO.lift(() => ignore(Directory.CreateDirectory(folder)))
            .MapFail(error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>()
                ? Fault.Of(RhinoReason.Unwritable, folder, inner: error)
                : error));

    public IO<Seq<(OutputName Name, FilePath Path)>> Resolve(RhinoDoc doc, Seq<OutputName> names)
        => from plan in Plan(doc, names)
           from created in unless(plan.Files.IsEmpty, EnsureFolder(plan.Folder)).As()
           select plan.Files;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FileViewer {
    public static IO<Unit> Reveal(Seq<FilePath> files)
        => files switch {
            [] => unitIO,
            _ when OperatingSystem.IsMacOS() => Selected(files).OnMainThread,
            _ when OperatingSystem.IsWindows() => RevealWindows(files),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion)),
        };

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Selected(Seq<FilePath> files)
        => files.Distinct().MapM(static file => use(() => NSUrl.FromFilename(file.To())))
            .Bind(urls => IO.lift(() => NSWorkspace.SharedWorkspace.ActivateFileViewer([.. urls]))).Bracket();

    [SupportedOSPlatform("windows")]
    private static IO<Unit> RevealWindows(Seq<FilePath> files)
        => Archives.OffThread(
            toSeq(files.Distinct().GroupBy(static file => file.Folder.To(), StringComparer.OrdinalIgnoreCase))
                .MapM(static group => IO.lift(() => {
                    Seq<FilePath> items = toSeq(group).Strict();
                    if (items is [var first, ..])
                        RevealFolder(first.Folder, items);
                }))
                .Map(unit));

    [SupportedOSPlatform("windows")]
    private static unsafe void RevealFolder(FolderPath folder, Seq<FilePath> group) {
        nint folderPidl = Shell.ILCreateFromPathW(folder.To());
        System.Collections.Generic.List<nint> owned = [];
        try {
            if (folderPidl is not 0) {
                nint[] children = new nint[group.Count];
                int count = 0;
                foreach (FilePath file in group) {
                    nint itemPidl = Shell.ILCreateFromPathW(file.To());
                    if (itemPidl is not 0) {
                        owned.Add(itemPidl);
                        children[count++] = Shell.ILFindLastID(itemPidl);
                    }
                }

                int hr;
                fixed (nint* items = children)
                    hr = Shell.SHOpenFolderAndSelectItems(folderPidl, (uint)count, count > 0 ? items : null, 0u);
                if (hr >= 0) return;
            }
        } finally {
            foreach (nint pidl in owned) Shell.ILFree(pidl);
            if (folderPidl is not 0) Shell.ILFree(folderPidl);
        }

        _ = group.Head.Iter(static first => {
            using Process? window = Process.Start(new ProcessStartInfo("explorer.exe") { UseShellExecute = false, ArgumentList = { "/select,", first.To() } });
        });
    }
}

file static partial class Shell {
    [LibraryImport("shell32.dll", StringMarshalling = StringMarshalling.Utf16)]
    internal static partial nint ILCreateFromPathW(string path);

    [LibraryImport("shell32.dll")]
    internal static partial nint ILFindLastID(nint pidl);

    [LibraryImport("shell32.dll")]
    internal static partial void ILFree(nint pidl);

    [LibraryImport("shell32.dll")]
    internal static unsafe partial int SHOpenFolderAndSelectItems(nint pidlFolder, uint cidl, nint* apidl, uint dwFlags);
}
