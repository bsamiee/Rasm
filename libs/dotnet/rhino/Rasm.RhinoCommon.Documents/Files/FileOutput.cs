using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<StorageReason>>]
public closed partial record OutputFolder : IConvertible<string> {
    public sealed record Absolute(FolderPath Folder) : OutputFolder;

    public sealed record BesideDocument(Seq<NamePart> Segments) : OutputFolder;

    private const string DocumentMark = "//";

    [MethodShape]
    public static Fin<OutputFolder> Validated(string value)
        => value.StartsWith(DocumentMark, StringComparison.Ordinal)
            ? toSeq(value[DocumentMark.Length..].Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries))
                .Traverse(static segment => NamePart.From(segment))
                .As()
                .Map<OutputFolder>(static segments => new BesideDocument(segments))
            : FolderPath.From(value).Map<OutputFolder>(static folder => new Absolute(folder));

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out OutputFolder? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(value, Validated, StorageReason.Invalid);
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
[ValidationError<Fault<StorageReason>>]
public closed partial record Stem : IConvertible<string> {
    public sealed record DocumentName : Stem {
        public bool FallbackToTitle { get; init; }
    }

    public sealed record Literal(NamePart Value) : Stem;

    private const string TitleFallback = "/" + nameof(DocumentName.FallbackToTitle);

    [MethodShape]
    public static Fin<Stem> Validated(string value)
        => value switch {
            TitleFallback => new DocumentName { FallbackToTitle = true },
            "" => new DocumentName(),
            _ => NamePart.From(value).Map(static Stem (part) => new Literal(part)),
        };

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out Stem? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(value, Validated, StorageReason.Invalid);
        return rejection;
    }

    public string ToValue()
        => this switch {
            DocumentName { FallbackToTitle: true } => TitleFallback,
            DocumentName => "",
            Literal { Value: var part } => part.To(),
        };

    public Fin<NamePart> Of(Option<FilePath> document) => Of(document, None);

    public Fin<NamePart> Of(Option<FilePath> document, Option<string> title)
        => this switch {
            DocumentName name => (document.Map(static path => path.To()) || title.Filter(_ => name.FallbackToTitle))
                .ToFin(Fault.Of(RhinoReason.Missing, this)).Bind(static path => NamePart.From(Path.GetFileNameWithoutExtension(path))),
            Literal { Value: var part } => part,
        };
}

public sealed record OutputAddress(FolderPath Folder, NamePart Stem);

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

    public IO<OutputAddress> Address(RhinoDoc doc)
        => from location in IO.lift(() => (Path: Conversions.Present(doc.Path), Title: Conversions.Present(doc.Name))).OnMainThread
           from document in IO.lift(location.Path.Traverse(static path => FilePath.From(path)).As())
           from place in IO.lift((Folder.Of(document), Stem.Of(document, location.Title)).Apply(static (folder, stem) => new OutputAddress(folder, stem)).As())
           select place;

    public IO<(FolderPath Folder, Seq<(OutputName Name, FilePath Path)> Files)> Plan(RhinoDoc doc, Seq<OutputName> names)
        => from place in Address(doc)
           from planned in Plan(place, names)
           select (place.Folder, planned);

    public IO<Seq<(OutputName Name, FilePath Path)>> Plan(OutputAddress address, Seq<OutputName> names)
        => OutputName.Plan(address.Folder, address.Stem, names, Convention, Mode);

    public IO<T> Reserve<T>(OutputAddress address, NamePart purpose, Seq<OutputName> names, Func<Seq<(OutputName Name, FilePath Path)>, IO<T>> publish)
        => FilePublication.Serialized(new FolderAddress(address.Folder, Owner: FolderOwner.Caller), purpose, Plan(address, names).Bind(publish));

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

public static partial class FileViewer {
    public static IO<Unit> Reveal(Seq<FilePath> files)
        => files switch {
            [] => unitIO,
            _ when OperatingSystem.IsMacOS() => Selected(files).OnMainThread,
            _ when OperatingSystem.IsWindows() => RevealWindows(files),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Environment.OSVersion)),
        };

    [Description("Opens a file in the application a person reads its kind with")]
    public static IO<Unit> Open(FilePath file)
        => IO.lift(() => {
            using Process? opened = Process.Start(new ProcessStartInfo(file.To()) { UseShellExecute = true });
        });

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
    private static void RevealFolder(FolderPath folder, Seq<FilePath> group) {
        nint folderPidl = ILCreateFromPathW(folder.To());
        System.Collections.Generic.List<nint> owned = [];
        try {
            if (folderPidl is not 0) {
                nint[] children = new nint[group.Count];
                int count = 0;
                foreach (FilePath file in group) {
                    nint itemPidl = ILCreateFromPathW(file.To());
                    if (itemPidl is not 0) {
                        owned.Add(itemPidl);
                        children[count++] = ILFindLastID(itemPidl);
                    }
                }

                int hr = SHOpenFolderAndSelectItems(folderPidl, (uint)count, count > 0 ? children : null, 0u);
                if (hr >= 0) return;
            }
        } finally {
            foreach (nint pidl in owned) ILFree(pidl);
            if (folderPidl is not 0) ILFree(folderPidl);
        }

        _ = group.Head.Iter(static first => {
            using Process? window = Process.Start(new ProcessStartInfo("explorer.exe") { UseShellExecute = false, ArgumentList = { "/select,", first.To() } });
        });
    }

    [LibraryImport("shell32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial nint ILCreateFromPathW(string path);

    [LibraryImport("shell32.dll")]
    private static partial nint ILFindLastID(nint pidl);

    [LibraryImport("shell32.dll")]
    private static partial void ILFree(nint pidl);

    [LibraryImport("shell32.dll")]
    private static partial int SHOpenFolderAndSelectItems(
        nint pidlFolder, uint cidl, [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 1)] nint[]? apidl, uint dwFlags);
}
