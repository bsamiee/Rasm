using System.ComponentModel;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("State of a file when it was looked at, to tell whether a later read is still of that file")]
public sealed record FileStamp(Option<(ulong VolumeId, ulong FileId)> Identity, long Length, DateTime Written) {
    public static IO<FileStamp> Of(FilePath path)
        => NativeFiles.Answered(path, (
            from stream in use(path.OpenRead)
            from identity in FilePublication.Identity(stream.SafeFileHandle, path)
            select new FileStamp(identity, RandomAccess.GetLength(stream.SafeFileHandle), File.GetLastWriteTimeUtc(stream.SafeFileHandle))).Bracket());

    [Description("Reads the file and fails where it changed since the stamp, before the read or during it")]
    public IO<T> Held<T>(FilePath path, IO<T> read) {
        IO<Unit> unchanged = Of(path).Bind(current => IO.lift(Fault.Unless(current == this, StorageReason.Contended, path)));
        return unchanged >> read.Bind(value => unchanged.Map(_ => value));
    }
}
