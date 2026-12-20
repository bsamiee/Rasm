using LanguageExt.Traits.Domain;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Files;

// --- [MODELS] --------------------------------------------------------------------------

/// <summary>Local filesystem store scoped to an owned root folder.</summary>
public sealed record FolderAddress(FolderPath Root, Durability Durability = Durability.ContentAndDirectory) : StoreAddress {
    internal const string Meta = ".meta";
    internal const string Manifest = ".manifest";
    internal const string Lock = ".lock";

    private static readonly FrozenSet<string> s_hidden = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, Meta, Manifest, Lock, FilePublication.Temporary.To());
    private static readonly FrozenDictionary<string, CodecKind> s_formats
        = CodecKind.Items.ToFrozenDictionary(static kind => $"{FileExtension.Mark}{kind.Key}", StringComparer.OrdinalIgnoreCase);

    /// <summary>Visit blobs in ordinal key order using bounded pages and return the number visited. Returning false stops scanning.</summary>
    public static Operation<long> Scan(Page page, Func<BlobMeta, IO<bool>> visit, int batchSize = 256)
        => Operation.For<FolderInterpreter, long>(Replay.Once, (store, _) => store.ScanBlobs(page, visit, batchSize));

    /// <summary>Stream blobs in filesystem enumeration order without global sorting and return the number visited. Returning false stops scanning.</summary>
    public static Operation<long> ScanUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> visit, Option<int> limit = default)
        => Operation.For<FolderInterpreter, long>(Replay.Once, (store, _) => store.ScanBlobsUnordered(prefix, visit, limit));

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => FilePublication.OffUi(FilePublication.Answered(Root, IO.lift(() => Directory.CreateDirectory(Root))))
            .Map(StoreInterpreter (_) => new FolderInterpreter(now, this, AtomHashMap<FilePath, StageLock>(), None));

    internal static bool Concealed(string relative) => toSeq(relative.Split('/')).Exists(static segment => Hidden(segment));

    internal static bool Hidden(ReadOnlySpan<char> name) => s_hidden.GetAlternateLookup<ReadOnlySpan<char>>().Contains(Path.GetExtension(name));

    internal static Option<(string Key, CodecKind Kind)> Document(string name)
        => s_formats.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue(Path.GetExtension(name.AsSpan()), out CodecKind? kind)
            ? Some((Key: Path.ChangeExtension(name, extension: null), Kind: kind))
            : None;

    internal static Fin<Seq<NamePart>> Parts(string key) => toSeq(key.Split('/')).Traverse(segment => Segment(key, segment)).As();

    private static Fin<NamePart> Segment(string key, string segment)
        => from part in NamePart.Exact(segment).MapFail(error => Fault.Of(StorageReason.Invalid, (Key: key, Segment: segment), inner: error))
           from visible in Fault.Unless(!Hidden(segment), StorageReason.Invalid, (Key: key, Segment: segment))
           select part;

    internal Fin<FilePath> ResolvedFile(string key) => Parts(key).Bind(Root.File);

    internal Fin<FolderPath> ResolvedFolder(string key) => Parts(key).Bind(Root.Subfolder);

    internal Fin<T> Staged<T>(string key) where T : DomainType<T, string>
        => Parts(key).Bind(parts => T.From(Path.Join([Root.To(), FilePublication.Temporary.To(), .. parts.Map(static part => part.To())])));

    internal Fin<Seq<(CodecKind Kind, FilePath Path)>> Documents(string collection, string key)
        => ResolvedFile($"{collection}/{key}").Bind(static stem => toSeq(CodecKind.Items).Traverse(kind => Document(stem, kind)).As());

    private static Fin<(CodecKind Kind, FilePath Path)> Document(FilePath stem, CodecKind kind) => FilePath.From($"{stem.To()}{FileExtension.Mark}{kind.Key}").Map(path => (Kind: kind, Path: path));

    internal static bool HasPrefixParent(ReadOnlySpan<char> key, FrozenSet<string> all)
        => key.LastIndexOf('/') is > 0 and var slash
            && (all.GetAlternateLookup<ReadOnlySpan<char>>().Contains(key[..slash]) || HasPrefixParent(key[..slash], all));

    internal Fin<Unit> Confined(string path)
        => FolderPath.Canonical(Root.To()).Bind(canonicalRoot => {
            string full = Path.GetFullPath(path);
            Fin<string> baseRoot = FolderPath.IsWithin(Root.To(), full)
                ? Root.To()
                : FolderPath.IsWithin(canonicalRoot, full)
                    ? canonicalRoot
                    : Fault.Of(StorageReason.AccessDenied, path);
            return baseRoot.Bind(origin => {
                string relative = Path.GetRelativePath(origin, full);
                Seq<string> segments = relative is "." ? Seq<string>() : toSeq(relative.Split(Path.DirectorySeparatorChar));
                return segments.FoldM(canonicalRoot, Resolve).As().Map(static _ => unit);
            });

            Fin<string> Resolve(string current, string segment)
                => new FileInfo(Path.Join(current, segment)) switch {
                    { LinkTarget: { } raw } => FolderPath.Canonical(Path.GetFullPath(raw, current))
                        .Bind<string>(resolved => FolderPath.IsWithin(canonicalRoot, resolved) ? resolved : Fault.Of(StorageReason.AccessDenied, path)),
                    var entry => entry.FullName,
                };
        });
}
