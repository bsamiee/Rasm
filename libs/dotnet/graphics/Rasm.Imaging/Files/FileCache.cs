using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Storage.Files;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class FileCache<T>(Func<string, IO<T>> read, Option<int> capacity = default) where T : notnull {
    private readonly IAsyncCache<(string Path, Option<FileStamp> Stamp), T> _held =
        capacity.Fold(new ConcurrentLruBuilder<(string Path, Option<FileStamp> Stamp), T>(), static (builder, size) => builder.WithCapacity(size))
            .WithAtomicGetOrAdd().AsAsyncCache().Build();

    public IO<T> Read(string path) {
        return IO.liftVAsync(async environment => {
            CancellationToken cancellation = environment.Token;
            cancellation.ThrowIfCancellationRequested();
            Task<T> loading = _held.GetOrAddAsync((path, FileStamp.At(path)), LoadAsync, environment.SyncContext).AsTask();
            try {
                return await loading.WaitAsync(cancellation).ConfigureAwait(false);
            } catch (OperationCanceledException) when (cancellation.IsCancellationRequested) {
                loading.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => ignore(loading.Exception));
                throw;
            }
        });

        async Task<T> LoadAsync((string Path, Option<FileStamp> Stamp) key, SynchronizationContext? context) {
            using EnvIO producer = EnvIO.New(token: CancellationToken.None, syncContext: context);
            IO<T> loaded = read(key.Path);
            return await (key.Stamp.IsNone ? loaded :
                from value in loaded
                from current in IO.lift(() => FileStamp.At(key.Path))
                from matched in IO.lift(Fault.Unless(current == key.Stamp, ImagingReason.Mismatch, key.Path))
                select value).RunAsync(producer).ConfigureAwait(false);
        }
    }

    public IO<Unit> Retain(Seq<string> paths) {
        FrozenSet<string> kept = paths.AsEnumerable().ToFrozenSet(StringComparer.Ordinal);
        return IO.lift(() => toSeq(_held.Keys.Where(key => !kept.Contains(key.Path)).ToArray()).Iter(key => ignore(_held.TryRemove(key))));
    }
}
