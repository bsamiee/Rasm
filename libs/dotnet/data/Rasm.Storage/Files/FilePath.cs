using System.Buffers;
using System.Globalization;
using System.Reflection;
using LanguageExt.Traits.Domain;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<StorageReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<NamePart, string, Fault<StorageReason>>))]
public sealed partial class NamePart : DomainType<NamePart, string> {
    internal static readonly SearchValues<char> s_reserved = SearchValues.Create([.. """*/:<"?>\|""", .. Enumerable.Sequence('\u0000', '\u001F', '\u0001')]);

    public static NamePart Ordinal(int position) => new(position.ToString(CultureInfo.InvariantCulture));
    public static Fin<NamePart> From(string value) => TryCreate(value, out NamePart? part, out Fault<StorageReason>? fault) ? part : fault;

    public static Fin<NamePart> Exact(string value)
        => value.Length > 0
            && !char.IsWhiteSpace(value[0])
            && !char.IsWhiteSpace(value[^1])
            && !value.AsSpan().Trim('.').IsEmpty
            && !value.AsSpan().ContainsAny(s_reserved)
            ? new NamePart(value)
            : Fault.Of(StorageReason.Invalid, (Type: typeof(NamePart), Value: value));

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref string value)
        => (validationError, value) = value.Trim() switch {
            var trimmed when trimmed.AsSpan().Trim('.').IsEmpty => (Fault.Of(StorageReason.Invalid, (Type: typeof(NamePart), Value: value)), value),
            var trimmed => (null, string.Create(trimmed.Length, trimmed, static (target, source) => source.AsSpan().ReplaceAny(target, s_reserved, '_'))),
        };
}

[ValueObject<string>]
[ValidationError<Fault<StorageReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<FileExtension, string, Fault<StorageReason>>))]
public sealed partial class FileExtension : DomainType<FileExtension, string> {
    internal const char Mark = '.';

    public string Name => _value[1..];

    public static Fin<FileExtension> From(string value) => TryCreate(value, out FileExtension? extension, out Fault<StorageReason>? fault) ? extension : fault;
    public static Fin<FileExtension> Named(string name) => From(Mark + name);
    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref string value)
        => validationError = value is [Mark, _, ..] && !value.AsSpan(1).ContainsAny(NamePart.s_reserved) && !value.AsSpan(1).Contains(Mark)
            ? null
            : Fault.Of(StorageReason.Invalid, (Type: typeof(FileExtension), Value: value));
}

[ValueObject<string>]
[ValidationError<Fault<StorageReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<FilePath, string, Fault<StorageReason>>))]
public sealed partial class FilePath : DomainType<FilePath, string> {
    private static readonly FileStreamOptions s_sequential = new() {
        Share = FileShare.ReadWrite | FileShare.Delete,
        Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
    };

    private static readonly FileStreamOptions s_flushable = new() {
        Access = OperatingSystem.IsWindows() ? FileAccess.ReadWrite : FileAccess.Read,
        Share = FileShare.ReadWrite | FileShare.Delete,
        Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
    };

    public Option<FileExtension> Extension => FileExtension.From(Path.GetExtension(_value)).ToOption();
    public FolderPath Folder => FolderPath.Of(Path.GetDirectoryName(_value.AsSpan()).ToString());

    public FilePath With(FileExtension extension) => new(Path.ChangeExtension(_value, extension.To()));

    internal FileStream OpenRead() => new(_value, s_sequential);
    internal FileStream OpenFlushable() => new(_value, s_flushable);

    public static Fin<FilePath> Of(Assembly installed, string relative)
        => installed.Location switch {
            { Length: 0 } => Fault.Of(StorageReason.NotFound, (Assembly: installed.GetName().Name, Relative: relative)),
            var location => From(Path.Join(Path.GetDirectoryName(location), relative)),
        };

    public static Fin<FilePath> From(string value) => TryCreate(value, out FilePath? path, out Fault<StorageReason>? fault) ? path : fault;
    public static Fin<Seq<FilePath>> From(Seq<FileSystemInfo> files) => files.Traverse(static file => From(file.FullName)).As();

    internal static FilePath Joined(FolderPath folder, NamePart name, FileExtension extension) => new(Path.Join(folder.To(), string.Concat(name.To(), extension.To())));

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref string value)
        => (validationError, value) = !value.Contains('\0', StringComparison.Ordinal)
            && Path.IsPathFullyQualified(value)
            && Path.GetFullPath(value) is var full
            && !Path.GetFileName(full.AsSpan()).IsEmpty
            ? (null, full)
            : (Fault.Of(StorageReason.Invalid, (Type: typeof(FilePath), Value: value)), value);
}

[ValueObject<string>]
[ValidationError<Fault<StorageReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<FolderPath, string, Fault<StorageReason>>))]
public sealed partial class FolderPath : DomainType<FolderPath, string> {
    public FilePath this[NamePart name, FileExtension extension] => FilePath.Joined(this, name, extension);
    public IO<long> FreeBytes => NativeFiles.Answered(this, IO.lift(() => new DriveInfo(Existing(new DirectoryInfo(_value)).FullName).AvailableFreeSpace)).OffUi;

    public Fin<FilePath> File(Seq<NamePart> segments)
        => segments.IsEmpty
            ? Fault.Of(StorageReason.Invalid, (Folder: this, Segments: segments))
            : FilePath.From(Path.Join([_value, .. segments.Map(static part => part.To())]));

    public Fin<FolderPath> Subfolder(Seq<NamePart> segments)
        => segments.IsEmpty
            ? this
            : From(Path.Join([_value, .. segments.Map(static part => part.To())]));

    public static Fin<Seq<NamePart>> RelativeSegments(string relative) => toSeq(relative.Split('/')).Traverse(NamePart.Exact).As();

    public Fin<string> RelativeKey(FilePath path)
        => from inside in Fault.Unless(IsWithin(_value, path.To()), StorageReason.Invalid, (Folder: this, Path: path))
           let relative = Path.GetRelativePath(_value, path.To()).Replace(Path.DirectorySeparatorChar, '/').Replace(Path.AltDirectorySeparatorChar, '/')
           from parts in FolderAddress.Parts(relative)
           select relative;

    public IO<Seq<FilePath>> Files(Seq<FileExtension> extensions, SearchOption scope = SearchOption.TopDirectoryOnly) {
        FrozenSet<string> suffixes = extensions.Map(static extension => extension.To()).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        return NativeFiles.Answered(this, IO.lift(() => toSeq(Directory.EnumerateFiles(_value, "*", scope)
                    .Where(path => suffixes.Count is 0 || suffixes.GetAlternateLookup<ReadOnlySpan<char>>().Contains(Path.GetExtension(path.AsSpan())))
                    .Order(StringComparer.Ordinal))
                .Traverse(FilePath.From)
                .As())
            | @catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<FilePath>())));
    }

    private static DirectoryInfo Existing(DirectoryInfo folder) => folder is { Exists: false, Parent: { } parent } ? Existing(parent) : folder;

    public static Fin<FolderPath> From(string value) => TryCreate(value, out FolderPath? folder, out Fault<StorageReason>? fault) ? folder : fault;

    internal static FolderPath Of(string path) => new(Path.TrimEndingDirectorySeparator(path));
    internal static Fin<string> Canonical(string path) => Canonical(Path.GetFullPath(path), HashSet<string>());

    internal static bool IsWithin(string root, string path) {
        StringComparison comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        string normalizedRoot = Path.TrimEndingDirectorySeparator(root);
        string normalizedPath = Path.TrimEndingDirectorySeparator(path);
        return string.Equals(normalizedPath, normalizedRoot, comparison)
            || (normalizedPath.StartsWith(normalizedRoot, comparison)
                && normalizedPath.Length > normalizedRoot.Length
                && (Path.EndsInDirectorySeparator(normalizedRoot) || normalizedPath[normalizedRoot.Length] == Path.DirectorySeparatorChar));
    }

    private static Fin<string> Canonical(string full, HashSet<string> links) {
        string normalized = Path.TrimEndingDirectorySeparator(full);
        return Path.GetDirectoryName(normalized) is { Length: > 0 } parent && !string.Equals(parent, normalized, StringComparison.Ordinal)
            ? Canonical(parent, links).Bind(resolvedParent => {
                string candidate = Path.Join(resolvedParent, Path.GetFileName(normalized));
                return new FileInfo(candidate).LinkTarget switch {
                    null => candidate,
                    _ when links.Contains(candidate) => Fault.Of(StorageReason.AccessDenied, candidate),
                    var raw => Canonical(Path.GetFullPath(raw, resolvedParent), links.Add(candidate)),
                };
            })
            : normalized;
    }

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref string value)
        => (validationError, value) = !value.Contains('\0', StringComparison.Ordinal) && Path.IsPathFullyQualified(value)
            ? (null, Path.TrimEndingDirectorySeparator(Path.GetFullPath(value)))
            : (Fault.Of(StorageReason.Invalid, (Type: typeof(FolderPath), Value: value)), value);
}
