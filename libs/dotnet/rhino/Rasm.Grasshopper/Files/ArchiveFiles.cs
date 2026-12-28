using GrasshopperIO.DataBase;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EmbeddedAsset(string Path, ContentDigest Digest, int ByteCount);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchiveFiles {

    // --- [ARCHIVES]

    extension(Archive) {
        public static IO<Archive> Load(FilePath path, Func<string, bool>? filter = null) => IO.lift(() => Loaded(path, filter));
    }

    extension(Archive archive) {
        public IO<Unit> Publish(FilePath path)
            => FilePublication.WritePath(path, staged => IO.lift(() => Try.lift(() => archive.Clone().Write(staged.To())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error))));
    }

    internal static Fin<Archive> Loaded(FilePath path, Func<string, bool>? filter)
        => Try.lift(() => Archive.Read(path.To(), filter ?? (static _ => true))).Run()
            .MapFail(error => Fault.Of(
                error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() ? RhinoReason.Missing : RhinoReason.Unreadable, path, inner: error));

    // --- [ASSETS]

    extension(Archive archive) {
        public IO<Seq<EmbeddedAsset>> ExportTo(File3dm model, Func<string, bool>? filter = null, DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            return Staged(staging =>
                from existing in Conversions.Rows(model.EmbeddedFiles)
                    .Traverse(file => ReadEmbeddedBytes(file, staging.FullName).Map(bytes => ContentDigest.Compute(kind, bytes))).As()
                let candidates = toSeq(archive.Paths)
                    .Filter(entry => filter?.Invoke(entry) is not false)
                    .Choose(entry => Optional(archive.GetData(entry)).Map(bytes => (Entry: entry, Bytes: bytes)))
                    .Strict()
                from transferred in Transfer(candidates, toHashSet(existing), kind, static item => item.Bytes,
                    (item, digest, bytes) => Try.lift(() => {
                        DirectoryInfo holder = staging.CreateSubdirectory(Guid.NewGuid().ToString("N"));
                        string path = Path.Join(holder.FullName, AssetLeaf(item.Entry, digest));
                        File.WriteAllBytes(path, bytes);
                        return model.EmbeddedFiles.Add(path);
                    }).Run()
                        .MapFail(error => Fault.Of(RhinoReason.Unwritable, item.Entry, inner: error))
                        .Bind(added => Fault.Unless(added, RhinoReason.Declined, item.Entry))
                        .Map(_ => item.Entry))
                select transferred);
        }

        public IO<Seq<EmbeddedAsset>> ImportFrom(File3dm model, string prefix = "Assets/", DigestKind? digestKind = null) {
            DigestKind kind = digestKind ?? DigestKind.Xxh128;
            string root = prefix.Trim(Archive.PathSeparator);
            return Staged(staging => Transfer(Conversions.Rows(model.EmbeddedFiles),
                toHashSet(toSeq(archive.Paths).Choose(entry => Optional(archive.GetData(entry))).Map(bytes => ContentDigest.Compute(kind, bytes))), kind,
                file => ReadEmbeddedBytes(file, staging.FullName),
                (file, digest, bytes) => {
                    string leaf = AssetLeaf(file.Filename, digest);
                    string Entry(string name) => root.Length is 0 ? name : $"{root}{Archive.PathSeparator}{name}";
                    Fin<string> Add(string path) => Try.lift(() => archive.AddDataUnsafe(path, bytes)).Run().Map(_ => path);
                    return Add(Entry(leaf)).BindFail(error => error.HasException<ArgumentException>()
                        ? Add(Entry($"{digest.Hex}.dat")) : error).MapFail(error => Fault.Of(RhinoReason.Unwritable, file.Filename, inner: error));
                }));
        }
    }

    private static IO<Seq<EmbeddedAsset>> Staged(Func<DirectoryInfo, Fin<Seq<EmbeddedAsset>>> body)
        => Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()),
                static directory => IO.lift(() => directory.Delete(recursive: true)))
            .Bind(directory => IO.lift(() => body(directory))).Bracket();

    private static Fin<Seq<EmbeddedAsset>> Transfer<T>(Seq<T> candidates, HashSet<ContentDigest> seen, DigestKind kind,
        Func<T, Fin<byte[]>> read, Func<T, ContentDigest, byte[], Fin<string>> write)
        => candidates.FoldM((Seen: seen, Added: Seq<EmbeddedAsset>()), (state, item) => read(item).Bind(bytes => {
            ContentDigest digest = ContentDigest.Compute(kind, bytes);
            return state.Seen.Contains(digest)
                ? state
                : write(item, digest, bytes).Map(entry => (state.Seen.Add(digest), state.Added.Add(new EmbeddedAsset(entry, digest, bytes.Length))));
        })).As().Map(static result => result.Added);

    private static string AssetLeaf(string entry, ContentDigest digest)
        => Path.GetFileName(entry.Replace('\\', '/')) is var leaf && !string.IsNullOrWhiteSpace(leaf) && leaf is not "." and not ".." ? leaf : $"{digest.Hex}.dat";

    private static Fin<byte[]> ReadEmbeddedBytes(File3dmEmbeddedFile file, string staging) {
        string tempFile = Path.Join(staging, Guid.NewGuid().ToString("N") + ".bin");
        return Try.lift(() => file.SaveToFile(tempFile)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error))
            .Bind(saved => Fault.Unless(saved, RhinoReason.Unreadable, file.Filename))
            .Bind(_ => Try.lift(() => File.ReadAllBytes(tempFile)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, file.Filename, inner: error)));
    }

    // --- [STORED_TYPES]

    public static IO<Unit> Resolved(Func<Guid, Option<Type>> resolve)
        => HostEvent.Of<GrasshopperIO.LinkTypeEventArgs>(static handler => GrasshopperIO.IO.LinkType += handler, static handler => GrasshopperIO.IO.LinkType -= handler)
            .Subscribe(args => (args.Type is null ? resolve(args.Identifier) : None).Iter(args.AssociateType));

    public static Seq<(Guid Id, Type Registered, Type Refused)> Conflicts(params Seq<Type> candidates) {
        Seq<(Guid Id, Type Type)> stored = candidates.Choose(static type => GrasshopperIO.IO.TryGetIoId(type, out Guid id, inherit: false) ? Some((Id: id, Type: type)) : None).Strict();
        HashMap<Guid, Type> holders = stored.Fold(HashMap<Guid, Type>(), static (held, row) => held.TryAdd(row.Id, Optional(GrasshopperIO.IO.ResolveType(row.Id)).IfNone(row.Type)));
        return stored.Choose(row => holders.Find(row.Id).Filter(holder => holder != row.Type).Map(holder => (row.Id, Registered: holder, Refused: row.Type))).Strict();
    }
}
