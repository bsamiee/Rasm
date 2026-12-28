using System.IO.Hashing;
using Microsoft.Win32.SafeHandles;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FileStamp(Option<(ulong VolumeId, ulong FileId)> Identity, long Length, DateTime Written) {
    public static IO<FileStamp> Of(FilePath path)
        => NativeFiles.Answered(path, use(path.OpenRead).Bind(stream => IO.lift(() => Of(stream.SafeFileHandle, path))).Bracket());

    public static Fin<FileStamp> Of(SafeFileHandle file, object subject)
        => NativeFiles.Identity(file, subject).Map(identity => new FileStamp(identity, RandomAccess.GetLength(file), File.GetLastWriteTimeUtc(file)));

    public static Option<FileStamp> At(string path)
        => Try.lift(() => {
            using SafeFileHandle file = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return Of(file, path);
        }).Run().ToOption();

    public IO<T> Held<T>(FilePath path, IO<T> read) {
        IO<Unit> unchanged = Of(path).Bind(current => IO.lift(Fault.Unless(current == this, StorageReason.Contended, path)));
        return unchanged >> read.Bind(value => unchanged.Map(_ => value));
    }

    public XxHash128 AppendDigest(XxHash128 hash)
        => hash.Optional(Identity, static (digest, file) => digest.Integer(file.VolumeId).Integer(file.FileId)).Integer(Length).Integer(Written.Ticks);
}
