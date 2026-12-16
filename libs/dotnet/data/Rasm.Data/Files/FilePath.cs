using System.Buffers;
using System.Globalization;
using System.Reflection;
using LanguageExt.Traits.Domain;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class NamePart : DomainType<NamePart, string> {
    internal static readonly SearchValues<char> s_reserved = SearchValues.Create([.. """*/:<"?>\|""", .. Enumerable.Sequence('\u0000', '\u001F', '\u0001')]);

    public static NamePart Ordinal(int position) => new(position.ToString(CultureInfo.InvariantCulture));

    public static Fin<NamePart> From(string value) => TryCreate(value, out NamePart? part, out Fault<DataReason>? fault) ? part : fault;

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => (validationError, value) = value.Trim() switch {
            var trimmed when trimmed.AsSpan().Trim('.').IsEmpty => (Fault.Of(DataReason.Invalid, (Type: typeof(NamePart), Value: value)), value),
            var trimmed => (null, string.Create(trimmed.Length, trimmed, static (target, source) => source.AsSpan().ReplaceAny(target, s_reserved, '_'))),
        };
}

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FileExtension : DomainType<FileExtension, string> {
    internal const char Mark = '.';

    public string Name => _value[1..];

    public static Fin<FileExtension> From(string value) => TryCreate(value, out FileExtension? extension, out Fault<DataReason>? fault) ? extension : fault;

    public static Fin<FileExtension> Named(string name) => From(Mark + name);

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => validationError = value is [Mark, _, ..] && !value.AsSpan(1).ContainsAny(NamePart.s_reserved) && !value.AsSpan(1).Contains(Mark)
            ? null
            : Fault.Of(DataReason.Invalid, (Type: typeof(FileExtension), Value: value));
}

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FilePath : DomainType<FilePath, string> {
    public Option<FileExtension> Extension => FileExtension.From(Path.GetExtension(_value)).ToOption();

    public FolderPath Folder => FolderPath.Create(Path.GetDirectoryName(_value.AsSpan()).ToString());

    public FilePath With(FileExtension extension) => new(Path.ChangeExtension(_value, extension.To()));

    internal IO<FileStream> Opened()
        => use(() => new FileStream(_value, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan }))
            | @catch(
                static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                error => IO.fail<FileStream>(Fault.Of(DataReason.NotFound, this, inner: error)));

    public static Fin<FilePath> Of(Assembly installed, string relative)
        => installed.Location switch {
            { Length: 0 } => Fault.Of(DataReason.NotFound, (Assembly: installed.GetName().Name, Relative: relative)),
            var location => From(Path.Join(Path.GetDirectoryName(location), relative)),
        };

    public static Fin<FilePath> From(string value) => TryCreate(value, out FilePath? path, out Fault<DataReason>? fault) ? path : fault;

    internal static FilePath Joined(FolderPath folder, NamePart name, FileExtension extension) => new(Path.Join(folder.To(), string.Concat(name.To(), extension.To())));

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => (validationError, value) = !value.Contains('\0', StringComparison.Ordinal) && Path.IsPathFullyQualified(value) && Path.GetFullPath(value) is var full && !Path.GetFileName(full.AsSpan()).IsEmpty
            ? (null, full)
            : (Fault.Of(DataReason.Invalid, (Type: typeof(FilePath), Value: value)), value);
}

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FolderPath : DomainType<FolderPath, string> {
    public FilePath this[NamePart name, FileExtension extension] => FilePath.Joined(this, name, extension);

    public IO<Seq<FilePath>> Files(Seq<FileExtension> extensions, SearchOption scope = SearchOption.TopDirectoryOnly)
        => IO.lift(() => toSeq(Directory.EnumerateFiles(_value, "*", scope)
                    .Where(path => extensions.IsEmpty || extensions.Exists(extension => Path.GetExtension(path.AsSpan()).Equals(extension.To(), StringComparison.OrdinalIgnoreCase)))
                    .Order(StringComparer.Ordinal))
                .Traverse(FilePath.From)
                .As())
            .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<FilePath>()));

    public static Fin<FolderPath> From(string value) => TryCreate(value, out FolderPath? folder, out Fault<DataReason>? fault) ? folder : fault;

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => (validationError, value) = !value.Contains('\0', StringComparison.Ordinal) && Path.IsPathFullyQualified(value)
            ? (null, Path.TrimEndingDirectorySeparator(Path.GetFullPath(value)))
            : (Fault.Of(DataReason.Invalid, (Type: typeof(FolderPath), Value: value)), value);
}
