using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class StageLock(FilePath path, FileStream stream, bool unlink) : IDisposable {
    private int _disposed;

    internal static IO<StageLock> TryAcquire(FilePath path, bool unlinkOnDispose)
        => NativeFiles.OffUi(NativeFiles.Answered(path, IO.lift(() => new FileStream(path, new FileStreamOptions {
            Mode = FileMode.OpenOrCreate,
            Access = FileAccess.ReadWrite,
            Share = FileShare.None,
            Options = OperatingSystem.IsWindows() && unlinkOnDispose ? FileOptions.DeleteOnClose : FileOptions.None,
        })).Transferring(held => OperatingSystem.IsWindows()
            ? IO.pure(new StageLock(path, held, unlink: false))
            : from handle in FilePublication.Identity(held.SafeFileHandle, path)
              from linked in FilePublication.Identity(path)
              from matched in IO.lift(Fault.Unless(handle.IsSome && handle == linked, StorageReason.Contended, path))
              select new StageLock(path, held, unlinkOnDispose))));

    internal static IO<StageLock> WaitAcquire(FilePath path, bool unlinkOnDispose)
        => +Monad.recur(5, delay => TryAcquire(path, unlinkOnDispose).Map(Next.Done<int, StageLock>)
            | @catch(StorageReason.Contended.IsCauseOf, _ => IO.liftAsync(env => Task.Delay(delay, env.Token).ToUnit())
                .Map(_ => Next.Loop<int, StageLock>(int.Min(delay * 2, 50)))));

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return;

        using FileStream owned = stream;
        if (unlink && NativeFiles.Identity(stream.SafeFileHandle, path).IfFail(None) is { IsSome: true } identity
            && NativeFiles.Identity(path, follow: false).IfFail(None) == identity) {
            try {
                File.Delete(path);
            } catch (DirectoryNotFoundException) {
            }
        }
    }
}
