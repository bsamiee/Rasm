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
              from linked in IO.lift(() => NativeFiles.Reopened(path))
              from matched in IO.lift(Fault.Unless(handle.IsSome && handle == linked, StorageReason.Contended, path))
              select new StageLock(path, held, unlinkOnDispose))));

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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FolderLocks {
    private static readonly Atom<HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>> s_gates = Atom(HashMap<string, (Lazy<SemaphoreSlim> Gate, int Users)>());

    internal static IO<T> Locked<T>(FolderPath folder, FolderAddress address, IO<T> body)
        => Serialized(folder.To(),
            IO.lift(FilePath.From(Path.Join(folder.To(), FolderAddress.Lock)))
                .Bind(lockPath => NativeFiles.OffUi(IO.lift(() => Directory.CreateDirectory(folder)))
                    .Bind(_ => StageLock.TryAcquire(lockPath, unlinkOnDispose: address.Owner is FolderOwner.Caller))
                    .RetryWhile(address.LockRetry, static error => StorageReason.Contended.IsCauseOf(error) || StorageReason.NotFound.IsCauseOf(error))
                    .Using(_ => body, static (lease, result) => Released(IO.lift(lease.Dispose), result)))
                .Ensuring(Vacated(address, folder)));

    internal static IO<Unit> Vacated(FolderAddress address, FolderPath folder)
        => address.Owner switch {
            FolderOwner.Store => unitIO,
            FolderOwner.Caller => NativeFiles.OffUi(IO.lift(() => toSeq(SuperLinq.SuperEnumerable.Generate(folder.To(), static held => Path.GetDirectoryName(held) ?? held)
                        .TakeWhile(held => FolderPath.IsWithin(address.Staging, held))
                        .TakeWhile(static held => !Directory.EnumerateFileSystemEntries(held).Any()))
                    .Iter(static held => Directory.Delete(held)))
                | @catch(static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(), static _ => unitIO)),
        };

    internal static IO<T> Serialized<T>(string key, IO<T> body)
        => IO.lift(() => s_gates.Swap(held => held.AddOrUpdate(key, static lease => (lease.Gate, Users: lease.Users + 1),
                (Gate: new Lazy<SemaphoreSlim>(static () => new SemaphoreSlim(1, 1)), Users: 1)))[key].Gate.Value)
            .Using(
                gate => IO.liftAsync(env => gate.WaitAsync(env.Token).ToUnit())
                    .Using(_ => body, (_, result) => Released(IO.lift(() => ignore(gate.Release())), result)),
                (gate, result) => Released(Left(key, gate), result));

    internal static IO<Unit> Released<T>(IO<Unit> release, Fin<T> result)
        => result switch {
            Fin<T>.Succ(StagedSet { State.Phase: StagePhase.Published } set) => FilePublication.AfterClaim(release, set),
            Fin<T>.Succ(SidecarEntry entry) => FilePublication.AfterClaim(release, entry),
            _ => release,
        };

    private static IO<Unit> Left(string key, SemaphoreSlim gate)
        => s_gates.SwapIO(held => held[key] switch {
            { Users: 1 } => held.Remove(key),
            var lease => held.SetItem(key, (lease.Gate, Users: lease.Users - 1)),
        }).Bind(remaining => when(!remaining.ContainsKey(key), IO.lift(gate.Dispose)).As());
}
