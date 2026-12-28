using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class FileCache<T>(Func<string, IO<T>> read, Option<int> capacity = default) where T : notnull {
    private readonly IAsyncCache<(string Path, Option<FileGeneration> Generation), T> _held =
        capacity.Fold(new ConcurrentLruBuilder<(string Path, Option<FileGeneration> Generation), T>(), static (builder, size) => builder.WithCapacity(size))
            .WithAtomicGetOrAdd().AsAsyncCache().Build();

    public IO<T> Read(string path) {
        return IO.liftVAsync(async environment => {
            CancellationToken cancellation = environment.Token;
            cancellation.ThrowIfCancellationRequested();
            Task<T> loading = _held.GetOrAddAsync((path, FileGeneration.At(path)), LoadAsync, environment.SyncContext).AsTask();
            try {
                return await loading.WaitAsync(cancellation).ConfigureAwait(false);
            } catch (OperationCanceledException) when (cancellation.IsCancellationRequested) {
                loading.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => ignore(loading.Exception));
                throw;
            }
        });

        async Task<T> LoadAsync((string Path, Option<FileGeneration> Generation) key, SynchronizationContext? context) {
            using EnvIO producer = EnvIO.New(token: CancellationToken.None, syncContext: context);
            IO<T> loaded = read(key.Path);
            return await (key.Generation.IsNone ? loaded :
                from value in loaded
                from current in IO.lift(() => FileGeneration.At(key.Path))
                from matched in IO.lift(Fault.Unless(current == key.Generation, ImagingReason.Mismatch, key.Path))
                select value).RunAsync(producer).ConfigureAwait(false);
        }
    }

    public IO<Unit> Retain(Seq<string> paths) {
        FrozenSet<string> kept = paths.AsEnumerable().ToFrozenSet(StringComparer.Ordinal);
        return IO.lift(() => toSeq(_held.Keys.Where(key => !kept.Contains(key.Path)).ToArray()).Iter(key => ignore(_held.TryRemove(key))));
    }
}

internal readonly record struct FileGeneration(long Length, DateTime Created, DateTime Written) {
    internal static FileGeneration Of(SafeFileHandle file) => new(RandomAccess.GetLength(file), File.GetCreationTimeUtc(file), File.GetLastWriteTimeUtc(file));

    internal static Option<FileGeneration> At(string path) => Try.lift(() => {
        using SafeFileHandle file = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        return Of(file);
    }).Run().ToOption();
}
