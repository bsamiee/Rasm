using LanguageExt.Traits.Domain;
using NodaTime;

namespace Rasm.Data.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FolderAddress(FolderPath Root, Durability Durability = Durability.ContentAndDirectory) : StoreAddress {
    internal const string Meta = ".meta";
    internal const string Manifest = ".manifest";
    internal const string Lock = ".lock";

    private static readonly FrozenSet<string> s_hidden = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, Meta, Manifest, Lock, FilePublication.Temporary.To());
    private static readonly FrozenDictionary<string, CodecKind> s_formats
        = CodecKind.Items.ToFrozenDictionary(static kind => $"{FileExtension.Mark}{kind.Key}", StringComparer.OrdinalIgnoreCase);

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => FilePublication.Answered(Root, IO.lift(() => Directory.CreateDirectory(Root)))
            .Map(StoreInterpreter (_) => new FolderInterpreter(now, this, AtomHashMap<FilePath, FileStream>(), None));

    internal static bool Concealed(string relative) => toSeq(relative.Split('/')).Exists(static segment => Hidden(segment));

    internal static bool Hidden(ReadOnlySpan<char> name) => s_hidden.GetAlternateLookup<ReadOnlySpan<char>>().Contains(Path.GetExtension(name));

    internal static Option<(string Key, CodecKind Kind)> Document(string name)
        => s_formats.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue(Path.GetExtension(name.AsSpan()), out CodecKind? kind)
            ? Some((Key: Path.ChangeExtension(name, extension: null), Kind: kind))
            : None;

    internal static Fin<Seq<string>> Segments(string key) => toSeq(key.Split('/')).Traverse(segment => Segment(key, segment)).As();

    private static Fin<string> Segment(string key, string segment)
        => from part in NamePart.From(segment)
           from valid in Fault.Unless(string.Equals(part.To(), segment, StringComparison.Ordinal) && !Hidden(segment), DataReason.Invalid, (Key: key, Segment: segment))
           select segment;

    internal Fin<T> Resolved<T>(string key) where T : DomainType<T, string> => Segments(key).Bind(segments => T.From(Path.Join([Root.To(), .. segments])));

    internal Fin<T> Staged<T>(string key) where T : DomainType<T, string> => Segments(key).Bind(segments => T.From(Path.Join([Root.To(), FilePublication.Temporary.To(), .. segments])));

    internal Fin<Seq<(CodecKind Kind, FilePath Path)>> Documents(string collection, string key)
        => Resolved<FilePath>($"{collection}/{key}").Bind(static stem => toSeq(CodecKind.Items).Traverse(kind => Document(stem, kind)).As());

    private static Fin<(CodecKind Kind, FilePath Path)> Document(FilePath stem, CodecKind kind) => FilePath.From($"{stem.To()}{FileExtension.Mark}{kind.Key}").Map(path => (Kind: kind, Path: path));

    internal Fin<Unit> Confined(string path)
        => (Path.GetRelativePath(Root, path) is var relative && relative is "." ? Seq<string>() : toSeq(relative.Split(Path.DirectorySeparatorChar)))
            .FoldM(
                Root.To(),
                (current, segment) => new FileInfo(Path.Join(current, segment)) switch {
                    { LinkTarget: { } raw } link
                        when (link.ResolveLinkTarget(returnFinalTarget: true)?.FullName ?? Path.GetFullPath(raw, current)) is var resolved
                        && Path.GetRelativePath(Root, resolved) is var reach
                        => Fault
                            .Unless(
                                !Path.IsPathRooted(reach) && reach is not ".." && !reach.StartsWith($"..{Path.DirectorySeparatorChar}", StringComparison.Ordinal),
                                DataReason.AccessDenied,
                                path)
                            .Map(_ => resolved),
                    var link => link.FullName,
                })
            .As()
            .Map(static _ => unit);
}
