using LanguageExt.Traits.Domain;
using NodaTime;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FolderOwner {
    Store,
    Caller,
}

public sealed record FolderAddress(FolderPath Root, Durability Durability = Durability.ContentAndDirectory, FolderOwner Owner = FolderOwner.Store) : StoreAddress {
    internal const string Meta = ".meta";
    internal const string Manifest = ".manifest";
    internal const string Lock = ".lock";
    internal const string Complete = ".published";

    private static readonly FrozenSet<string> s_hidden = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, Meta, Manifest, Lock, FileStage.Temporary.To());
    private static readonly FrozenDictionary<string, (CodecKind Kind, int Order)> s_formats
        = CodecKind.Items.Index().ToFrozenDictionary(static row => $"{FileExtension.Mark}{row.Item.Key}",
            static row => (Kind: row.Item, Order: row.Index), StringComparer.OrdinalIgnoreCase);

    public Option<NodaTime.Duration> Polling { get; init; }

    public int WatchCapacity { get; init; } = WatchSubscription.DefaultCapacity;

    public Schedule LockRetry { get; init; } = Schedule.exponential(TimeSpan.FromMilliseconds(5)) | Schedule.maxDelay(TimeSpan.FromMilliseconds(50));

    public Schedule StageRetry { get; init; } = Schedule.spaced(TimeSpan.FromMilliseconds(250)) | Schedule.recurs(40);

    internal Option<NodaTime.Duration> Looks => Polling || Some(NodaTime.Duration.FromSeconds(2)).Filter(_ => NativeFiles.Shared(Root));

    public IO<Instant> Clock
        => NativeFiles.Answered(Root, NativeFiles.OffUi(IO.lift(() => Directory.CreateDirectory(Root))).Bind(_ => FileStage.Reserved(Root)
            .Using(static folder => IO.lift(() => Directory.GetLastWriteTimeUtc(folder).ToInstant()), FileStage.Removed)));

    public static Operation<long> ScanUnordered(Option<string> prefix, Func<BlobMeta, IO<bool>> continueAfter, Option<int> limit = default)
        => Operation.For<FolderInterpreter, long>(Replay.Once, (store, _) => store.ScanBlobsUnordered(prefix, continueAfter, limit));

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => NativeFiles.OffUi(NativeFiles.Answered(Root, IO.lift(() => Directory.CreateDirectory(Root))))
            .Map(StoreInterpreter (_) => new FolderInterpreter(now, this, AtomHashMap<FilePath, StageLock>(), None));

    internal static bool Concealed(string relative) => toSeq(relative.Split('/')).Exists(static segment => Hidden(segment));

    internal static bool Hidden(ReadOnlySpan<char> name) => s_hidden.GetAlternateLookup<ReadOnlySpan<char>>().Contains(Path.GetExtension(name));

    internal static Option<(string Key, CodecKind Kind, int Order)> Document(string name)
        => s_formats.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue(Path.GetExtension(name.AsSpan()), out (CodecKind Kind, int Order) format)
            ? Some((Key: Path.ChangeExtension(name, extension: null), format.Kind, format.Order))
            : None;

    internal static Fin<Seq<NamePart>> Parts(string key)
        => from parts in FolderPath.RelativeSegments(key).MapFail(error => Fault.Of(StorageReason.Invalid, key, inner: error))
           from visible in Fault.Unless(!parts.Exists(static part => Hidden(part.To())), StorageReason.Invalid, key)
           select parts;

    internal Fin<FilePath> ResolvedFile(string key) => Parts(key).Bind(Root.File);

    internal Fin<FolderPath> ResolvedFolder(string key) => Parts(key).Bind(Root.Subfolder);

    internal string Staging => Path.Join(Root.To(), FileStage.Temporary.To());

    internal Fin<T> Staged<T>(string key) where T : DomainType<T, string>
        => Parts(key).Bind(parts => T.From(Path.Join([Staging, .. parts.Map(static part => part.To())])));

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
